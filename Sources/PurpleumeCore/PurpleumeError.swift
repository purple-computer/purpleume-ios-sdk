import Foundation

/// Stable, machine-readable error codes. The raw values are the same strings the Web SDK uses.
///
/// Server-originated codes match the REST API. Client-side codes:
/// - `invalidToken`: the token is malformed or carries no region.
/// - `unsupported`: a capability is missing on this device (Web: `unsupported_browser`).
/// - `connectionFailed`: the server could not be reached or media could not be established.
/// - `timeout`: an operation did not complete in time.
/// - `notConnected`: the call needs a connected room.
/// - `notFound`: nobody a message was addressed to is in the room (`Room.sendMessage`).
/// - `devicePermissionDenied` / `deviceNotFound` / `deviceInUse`: capture failed.
/// - `aborted`: cancelled through task cancellation or by `disconnect()`.
public enum PurpleumeErrorCode: String, Sendable, CaseIterable {
    case invalidRequest = "invalid_request"
    case invalidToken = "invalid_token"
    case unauthorized
    case forbidden
    case accountSuspended = "account_suspended"
    case rateLimited = "rate_limited"
    case limitExceeded = "limit_exceeded"
    case regionUnknown = "region_unknown"
    case regionAtCapacity = "region_at_capacity"
    case unsupported = "unsupported_browser"
    case connectionFailed = "connection_failed"
    case timeout
    case notConnected = "not_connected"
    case notFound = "not_found"
    case devicePermissionDenied = "device_permission_denied"
    case deviceNotFound = "device_not_found"
    case deviceInUse = "device_in_use"
    case aborted
    case `internal`
    case unknown
}

/// The only error type the SDK throws. Branch on `code`; `message` is for humans and may change.
public struct PurpleumeError: Error, Sendable, CustomStringConvertible, LocalizedError {
    /// Stable machine-readable code.
    public let code: PurpleumeErrorCode
    /// Human-readable explanation. Never contains tokens or SDP.
    public let message: String
    /// True when trying the same call again later can succeed.
    public let retryable: Bool
    /// Suggested wait before retrying. Set with `rateLimited` when the server gave one.
    public let retryAfterMs: Int?
    /// Description of the underlying error, if any (already redacted).
    public let underlying: String?
    /// Server-provided refinement of `code`, when there is one (`error.reason`, protocol
    /// section 5.3). Open-ended: treat unknown values as opaque. Today:
    /// - with `forbidden` on a refused join: `"moderation_unavailable_in_region"` (the project
    ///   requires moderated video and this region cannot analyse it), `"plan_resolution_limit"`
    ///   (the token's `maxResolution` is above the project's plan) or
    ///   `"room_resolution_mismatch"` (the room is open with another `maxResolution`);
    /// - with `regionAtCapacity`: `"home_unreachable"` (the node cannot reach the core that holds
    ///   the room), `"draining"` (the node is draining) or `"token_in_use"` (the session this
    ///   token opened is still connected through another endpoint);
    /// - on the error of `disconnected` after a `kicked` message: its `reason` (`"kicked"`,
    ///   `"banned"`, `"moderation"`, `"room_closed"`, `"replaced"`, `"account_suspended"`,
    ///   `"free_allowance_exhausted"`).
    public let reason: String?
    /// Which limit was hit, when the server named it (`error.limit` / `rejected[].limit`,
    /// protocol section 5.3): `"publish_tracks"` / `"subscribe_tracks"` on a refused publish
    /// or subscribe, `"room_participants"` / `"project_participants"` with `limitExceeded` on
    /// a refused join, `"region_capacity"` with `regionAtCapacity`. Open-ended; `nil` when
    /// the server did not say.
    public let limit: String?
    /// The error code exactly as the server sent it (`error.code`), for errors that came from
    /// the server; `nil` for errors raised by the SDK itself. A code this SDK version does not
    /// list becomes `code == .unknown` and is kept here unchanged, so you can still branch on
    /// it. Wire-only codes folded into a public one (`token_expired` → `unauthorized`, ...) are
    /// kept here too.
    public let serverCode: String?

    private static let retryableCodes: Set<PurpleumeErrorCode> = [
        .rateLimited, .regionAtCapacity, .connectionFailed, .timeout, .deviceInUse, .internal,
    ]

    public init(
        _ code: PurpleumeErrorCode,
        _ message: String,
        retryable: Bool? = nil,
        retryAfterMs: Int? = nil,
        cause: Error? = nil,
        reason: String? = nil,
        limit: String? = nil,
        serverCode: String? = nil
    ) {
        self.reason = reason
        self.limit = limit
        self.serverCode = serverCode
        self.code = code
        self.message = message
        self.retryable = retryable ?? PurpleumeError.retryableCodes.contains(code)
        self.retryAfterMs = retryAfterMs
        if let cause = cause {
            self.underlying = Redactor.redact(string: String(describing: cause))
        } else {
            self.underlying = nil
        }
    }

    public var description: String { "PurpleumeError(\(code.rawValue)): \(message)" }
    public var errorDescription: String? { message }

    /// Wrap anything thrown into a PurpleumeError, keeping existing ones as they are.
    public static func wrap(_ error: Error, fallback: PurpleumeErrorCode = .unknown, message: String? = nil) -> PurpleumeError {
        if let e = error as? PurpleumeError { return e }
        if error is CancellationError { return PurpleumeError(.aborted, message ?? "the operation was cancelled") }
        return PurpleumeError(fallback, message ?? "unexpected error", cause: error)
    }

    /// Map a signaling error code (protocol section 5.3) to the public code.
    /// Wire-only codes are folded into the closest public one.
    public static func publicCode(wire: String?) -> PurpleumeErrorCode {
        switch wire {
        case "invalid_request": return .invalidRequest
        case "unauthorized": return .unauthorized
        case "forbidden": return .forbidden
        case "account_suspended": return .accountSuspended
        case "rate_limited": return .rateLimited
        case "limit_exceeded": return .limitExceeded
        case "region_at_capacity": return .regionAtCapacity
        case "internal": return .internal
        case "token_expired", "region_mismatch": return .unauthorized
        case "banned": return .forbidden
        // The thing addressed is gone; documented as `not_connected`.
        case "not_found": return .notConnected
        case "negotiation_failed": return .connectionFailed
        default: return .unknown
        }
    }

    /// Build the error for a signaling `error` message.
    public static func fromWire(code: String?, message: String?, retryAfter: Double?, reason: String? = nil, limit: String? = nil) -> PurpleumeError {
        // An absent or empty code: the server gave none.
        let code = (code?.isEmpty == false) ? code : nil
        let pub = publicCode(wire: code)
        let text = (message?.isEmpty == false) ? message! : "server error: \(code ?? "unknown")"
        let retryAfterMs: Int? = (retryAfter ?? 0) > 0 ? Int((retryAfter! * 1000).rounded()) : nil
        // A rejected token never becomes valid by itself; a new one is needed.
        let retryable: Bool? = pub == .unauthorized ? false : nil
        return PurpleumeError(pub, text, retryable: retryable, retryAfterMs: retryAfterMs, reason: reason, limit: limit, serverCode: code)
    }

    /// Public code implied by a WebSocket close code when no `error` message was seen.
    public static func code(forClose closeCode: Int) -> PurpleumeErrorCode {
        switch closeCode {
        case 4400: return .invalidRequest
        case 4401: return .unauthorized
        case 4000, 4403: return .forbidden
        case 4429: return .rateLimited
        case 4503: return .regionAtCapacity
        default: return .connectionFailed
        }
    }
}
