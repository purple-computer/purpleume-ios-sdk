import Foundation

/// Exponential backoff with full jitter: a uniform random delay in
/// `[0, min(maxDelayMs, initialDelayMs * 2^(attempt-1))]`.
///
/// Full jitter (rather than "delay plus a little noise") spreads a crowd of clients that lost
/// the same node over the whole window.
public func backoffDelay(attempt: Int, initialDelayMs: Int, maxDelayMs: Int, random: Double) -> Int {
    let exp = min(max(attempt, 1) - 1, 30)
    let ceiling = min(Double(maxDelayMs), Double(initialDelayMs) * pow(2.0, Double(exp)))
    return Int((random * ceiling).rounded())
}

/// What a WebSocket close code asks the client to do (protocol section 6).
public enum CloseAction: Equatable, Sendable {
    /// The session is over; do not come back.
    case terminal(DisconnectReason)
    /// Reconnect with `resume` and backoff.
    case resume
    /// The node drained: join afresh, no `resume`.
    case fresh
    /// The token was rejected: fetch a new one and join once.
    case token
    /// Wait `retryAfter`, then reconnect with backoff.
    case rateLimited
    /// The region is full: slower backoff.
    case capacity

    var isTerminal: Bool {
        if case .terminal = self { return true }
        return false
    }
}

public enum ClosePolicy {
    /// Jitter for a rejoin after a drained node closed us (`4002`): "immediately, small jitter".
    public static let freshJitterMs = 250

    /// Classify a close code. Unknown 4xxx codes mean "do not retry"; anything else unknown is a
    /// network fault.
    public static func classify(_ code: Int) -> CloseAction {
        switch code {
        case 1000:
            // A normal close the client did not ask for: the server is done with us.
            return .terminal(.unknown)
        case 4000: return .terminal(.kicked)
        case 4001: return .terminal(.roomClosed)
        case 4002: return .fresh
        case 4003: return .terminal(.replaced)
        case 4400: return .terminal(.protocolError)
        case 4401: return .token
        case 4403: return .terminal(.forbidden)
        case 4408: return .resume
        case 4429: return .rateLimited
        case 4503: return .capacity
        default:
            return (4000...4999).contains(code) ? .terminal(.unknown) : .resume
        }
    }

    /// The close code a `kicked` message announces by its reason (protocol, `kicked`): the server
    /// is done with the participant, so a close that then arrives with another code (a 1006 when
    /// the socket drops before the close frame) ends the room all the same instead of rejoining.
    /// An unknown reason counts as `kicked` (4000).
    public static func closeCode(forKicked reason: String?) -> Int {
        switch reason {
        case "room_closed": return 4001
        case "replaced": return 4003
        case "account_suspended", "free_allowance_exhausted": return 4403
        default: return 4000
        }
    }

    /// The reason to report when the close is retryable but reconnection is disabled or impossible.
    public static func reasonWithoutRetry(_ action: CloseAction, code: Int) -> DisconnectReason {
        switch action {
        case .terminal(let reason): return reason
        case .fresh: return .serverRestart
        case .token: return .unauthorized
        case .rateLimited: return .rateLimited
        case .capacity: return .regionAtCapacity
        case .resume: return code == 4408 ? .idleTimeout : .reconnectFailed
        }
    }

    /// Delay before reconnect attempt `attempt` (1-based).
    /// - Parameter retryAfterMs: The server's `retryAfter`, with `rateLimited`.
    /// - Parameter random: A uniform value in `[0, 1)`.
    public static func reconnectDelay(
        _ action: CloseAction,
        attempt: Int,
        policy: ReconnectPolicy,
        retryAfterMs: Int?,
        random: Double
    ) -> Int {
        switch action {
        case .fresh:
            return Int((random * Double(freshJitterMs)).rounded())
        case .capacity:
            // Section 6: start at 2 s, cap 30 s.
            return backoffDelay(
                attempt: attempt,
                initialDelayMs: max(policy.initialDelayMs, 2000),
                maxDelayMs: max(policy.maxDelayMs, 30_000),
                random: random)
        case .rateLimited:
            // Never earlier than the server asked (at least 1 s), then the usual backoff on top.
            return max(retryAfterMs ?? 0, 1000)
                + backoffDelay(attempt: attempt, initialDelayMs: policy.initialDelayMs, maxDelayMs: policy.maxDelayMs, random: random)
        default:
            return backoffDelay(attempt: attempt, initialDelayMs: policy.initialDelayMs, maxDelayMs: policy.maxDelayMs, random: random)
        }
    }

    /// Close code implied by a fatal wire error when the close frame itself was not seen.
    public static func closeCode(forWire code: String) -> Int {
        switch code {
        case "invalid_request": return 4400
        case "unauthorized", "token_expired", "region_mismatch": return 4401
        // Only fatal errors come here; a fatal `forbidden` is a refused join (for example
        // `moderation_unavailable_in_region` or `plan_resolution_limit`): never retried.
        case "forbidden", "account_suspended", "banned", "limit_exceeded": return 4403
        case "rate_limited": return 4429
        case "region_at_capacity": return 4503
        default: return 1011
        }
    }
}
