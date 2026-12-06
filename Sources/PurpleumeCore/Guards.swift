import Foundation

// Small pieces of logic that the iOS-only layer (PurpleumeRTC) relies on, kept here so that
// `swift test` on a Mac can exercise them.

/// Which video codecs a transceiver offers, and in which order (O3 MB2).
///
/// The same rule as the Android SDK (`android/WebRtc.kt`): VP8 and H.264 with their retransmission
/// and FEC companions, VP8 first. Every receive section of an offer lists the codecs it accepts,
/// so offering every codec the factory knows makes a large room's offer several times bigger,
/// and the server refuses a signaling message above 64 KiB. VP8 first makes the publish codec
/// the same as Web, Android and React Native.
public enum VideoCodecPreference {
    /// Codec names kept, upper case.
    public static let kept: Set<String> = ["VP8", "H264", "RTX", "RED", "ULPFEC", "FLEXFEC-03"]

    /// Indices into `names` (codec names as the capabilities list them) of the codecs to offer,
    /// VP8 first, the others in their original order.
    public static func order(_ names: [String]) -> [Int] {
        let usable = names.indices.filter { kept.contains(names[$0].uppercased()) }
        let vp8 = usable.filter { names[$0].uppercased() == "VP8" }
        return vp8 + usable.filter { names[$0].uppercased() != "VP8" }
    }
}

/// Wait for `operation` at most `ms` (O3 MB14). On time out throws `timeout`, and the operation
/// is left to finish on its own: it is cancelled, but an operation that ignores cancellation
/// (an application's token provider, say) cannot hold the caller.
public func withDeadline<T: Sendable>(
    ms: Int, tag: SleepTag, scheduler: Scheduler, message: String,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = DeadlineRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            race.start(c)
            let work = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            let timer = Task {
                do {
                    try await scheduler.sleep(ms: ms, tag: tag)
                } catch {
                    return
                }
                race.finish(.failure(PurpleumeError(.timeout, message)))
            }
            race.onFinish = {
                work.cancel()
                timer.cancel()
            }
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

private final class DeadlineRace<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var early: Result<T, Error>?
    private var done = false
    private var _onFinish: (() -> Void)?

    var onFinish: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onFinish }
        set {
            lock.lock()
            let runNow = done
            _onFinish = runNow ? nil : newValue
            lock.unlock()
            if runNow { newValue?() }
        }
    }

    func start(_ c: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result = early {
            early = nil
            lock.unlock()
            c.resume(with: result)
            return
        }
        continuation = done ? nil : c
        lock.unlock()
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        let c = continuation
        continuation = nil
        if c == nil { early = result }
        let cleanup = _onFinish
        _onFinish = nil
        lock.unlock()
        c?.resume(with: result)
        cleanup?()
    }
}

/// The sources with a publish in progress (O3 MB10). A second `publishCamera` while the first
/// is still starting the camera is refused, so that the loser cannot take the winner's capture
/// down with it.
public struct PublishClaims: Sendable {
    private var claimed: Set<TrackSource> = []

    public init() {}

    /// - Throws: `invalidRequest`, the same as for a source that is already published.
    public mutating func claim(_ source: TrackSource, kind: TrackKind) throws {
        guard claimed.insert(source).inserted else {
            throw PurpleumeError(.invalidRequest, "a \(source.rawValue) \(kind.rawValue) track is already being published")
        }
    }

    public mutating func release(_ source: TrackSource) {
        claimed.remove(source)
    }

    public func isClaimed(_ source: TrackSource) -> Bool {
        claimed.contains(source)
    }
}

/// How many rooms of the process use the audio session (O3 MB16). The session is activated by
/// the first and deactivated by the last, so that leaving one room does not silence another.
public final class AudioSessionUsers: @unchecked Sendable {
    public static let shared = AudioSessionUsers()

    private let lock = NSLock()
    private var count = 0

    public init() {}

    /// True for the first user: the caller activates the session.
    public func acquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count == 1
    }

    /// True for the last user: the caller deactivates the session.
    public func release() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { return false }
        count -= 1
        return count == 0
    }

    public var users: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Events kept for a consumer that does not keep up, and the warning when some are lost
/// (O3 MB9). The same bound as the Android SDK: 256, the oldest dropped first.
public final class EventDropWarning: @unchecked Sendable {
    /// Events kept per consumer, and before the first consumer.
    public static let buffered = 256

    private let lock = NSLock()
    private var warned = false
    private let logger: PurpleumeLogger

    public init(logger: PurpleumeLogger) {
        self.logger = logger
    }

    /// Call when an event was dropped. Warns once.
    public func dropped() {
        lock.lock()
        let first = !warned
        warned = true
        lock.unlock()
        if first {
            logger.warn("room events are not being consumed fast enough: the oldest are being dropped", ["kept": EventDropWarning.buffered])
        }
    }

    /// Yield to a stream built with `.bufferingNewest(buffered)`, warning once on a drop.
    public func yield<Element>(_ element: Element, to continuation: AsyncStream<Element>.Continuation) {
        if case .dropped = continuation.yield(element) { dropped() }
    }
}
