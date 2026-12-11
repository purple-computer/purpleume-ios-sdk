import Foundation

/// What a sleep is for. Production code ignores it; test schedulers use it to find and fire
/// one specific timer deterministically instead of advancing wall-clock time.
public enum SleepTag: String, Sendable {
    case openTimeout
    case requestTimeout
    case closeWait
    case keepalive
    case operationTimeout
    case tokenProvider
    case reconnectDelay
    case drainDelay
    case iceGrace
    case qualityMonitor
    case networkProbe
    case messagesHello
    case messagesAck
    case messagesPing
    case messagesProbe
    case messagesRetry
    case messagesOpenWait
    case adaptiveDebounce
}

/// Time, timers and randomness. Injected so that nothing in the engine waits on a real clock in tests.
public protocol Scheduler: Sendable {
    /// Milliseconds since the Unix epoch.
    func nowMs() -> Double
    /// Suspend for `ms`. Throws `CancellationError` when the calling task is cancelled.
    func sleep(ms: Int, tag: SleepTag) async throws
    /// Uniform random value in `[0, 1)`.
    func random() -> Double
}

/// The real clock.
public struct SystemScheduler: Scheduler {
    public init() {}

    public func nowMs() -> Double {
        Date().timeIntervalSince1970 * 1000
    }

    public func sleep(ms: Int, tag: SleepTag) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
    }

    public func random() -> Double {
        Double.random(in: 0..<1)
    }
}
