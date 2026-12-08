import Foundation
import XCTest
@testable import PurpleumeCore

// Test doubles for the engine: a manual clock, a scripted signaling server and a fake
// PeerConnection. Protocol timers never run on the real clock: a test finds a pending sleep by
// its tag and fires it. `waitUntil` only bridges the gap until asynchronous work has settled.

// MARK: - Waiting

/// Poll until `condition` holds. Fails the test (and returns false) after `timeout` seconds.
@discardableResult
func waitUntil(
    _ what: String,
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline {
            XCTFail("timed out waiting for \(what)", file: file, line: line)
            return false
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return true
}

struct TestTimeout: Error {}

/// Runs an async operation in a task and lets the test wait for its outcome with a deadline,
/// so that a missing reply fails the test instead of hanging it.
final class Outcome<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    init(_ operation: @escaping @Sendable () async throws -> T) {
        Task {
            let r: Result<T, Error>
            do {
                r = .success(try await operation())
            } catch {
                r = .failure(error)
            }
            self.lock.lock()
            self.result = r
            self.lock.unlock()
        }
    }

    var isDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    private var current: Result<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }

    /// The value, or the thrown error. Throws `TestTimeout` when it does not settle in time.
    func value(file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        await waitUntil("an operation to finish", file: file, line: line) { self.isDone }
        guard let r = current else { throw TestTimeout() }
        return try r.get()
    }

    /// The `PurpleumeError` the operation failed with; fails the test when it succeeded.
    func error(file: StaticString = #filePath, line: UInt = #line) async -> PurpleumeError? {
        await waitUntil("an operation to fail", file: file, line: line) { self.isDone }
        guard let r = current else { return nil }
        switch r {
        case .success:
            XCTFail("expected an error", file: file, line: line)
            return nil
        case .failure(let e):
            guard let pe = e as? PurpleumeError else {
                XCTFail("expected a PurpleumeError, got \(e)", file: file, line: line)
                return nil
            }
            return pe
        }
    }
}

// MARK: - Clock

/// A clock that only moves when the test says so.
final class ManualScheduler: Scheduler, @unchecked Sendable {
    private struct Sleeper {
        let id: Int
        let tag: SleepTag
        let ms: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var now: Double = 1_800_000_000_000
    private var sleepers: [Sleeper] = []
    private var nextId = 0
    private var randomValue = 0.5
    /// Every sleep ever requested, in order.
    private var history: [(tag: SleepTag, ms: Int)] = []

    func nowMs() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return now
    }

    func random() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return randomValue
    }

    func setRandom(_ value: Double) {
        lock.lock()
        randomValue = value
        lock.unlock()
    }

    /// Move the clock without firing anything.
    func advance(ms: Double) {
        lock.lock()
        now += ms
        lock.unlock()
    }

    func sleep(ms: Int, tag: SleepTag) async throws {
        lock.lock()
        nextId += 1
        let id = nextId
        lock.unlock()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                self.lock.lock()
                if Task.isCancelled {
                    self.lock.unlock()
                    c.resume(throwing: CancellationError())
                    return
                }
                self.history.append((tag, ms))
                self.sleepers.append(Sleeper(id: id, tag: tag, ms: ms, continuation: c))
                self.lock.unlock()
            }
        } onCancel: {
            self.cancelSleeper(id)
        }
    }

    private func cancelSleeper(_ id: Int) {
        lock.lock()
        var sleeper: Sleeper?
        if let index = sleepers.firstIndex(where: { $0.id == id }) {
            sleeper = sleepers.remove(at: index)
        }
        lock.unlock()
        sleeper?.continuation.resume(throwing: CancellationError())
    }

    /// Durations of the pending sleeps with `tag`, oldest first.
    func pending(_ tag: SleepTag) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.filter { $0.tag == tag }.map { $0.ms }
    }

    /// Durations of every sleep with `tag` that was ever requested, oldest first.
    func requested(_ tag: SleepTag) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return history.filter { $0.tag == tag }.map { $0.ms }
    }

    /// Fire the oldest pending sleep with `tag`, moving the clock forward by its duration.
    /// Returns false when there is none.
    @discardableResult
    func fire(_ tag: SleepTag) -> Bool {
        lock.lock()
        guard let index = sleepers.firstIndex(where: { $0.tag == tag }) else {
            lock.unlock()
            return false
        }
        let sleeper = sleepers.remove(at: index)
        now += Double(sleeper.ms)
        lock.unlock()
        sleeper.continuation.resume()
        return true
    }

    /// Wait until a sleep with `tag` is pending, then fire it. Returns its duration.
    @discardableResult
    func fireWhenPending(_ tag: SleepTag, file: StaticString = #filePath, line: UInt = #line) async -> Int? {
        let ok = await waitUntil("a pending \(tag.rawValue) sleep", file: file, line: line) { !self.pending(tag).isEmpty }
        guard ok, let ms = pending(tag).first else { return nil }
        fire(tag)
        return ms
    }

    /// End every pending sleep. Call at the end of a test.
    func cancelAll() {
        lock.lock()
        let all = sleepers
        sleepers = []
        lock.unlock()
        for s in all { s.continuation.resume(throwing: CancellationError()) }
    }
}

// MARK: - Signaling

/// The client side of one scripted WebSocket.
final class FakeTransport: SignalingTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<TransportEvent>.Continuation?
    private var sentFrames: [String] = []
    private var _url: URL?
    private var _closeCode: Int?
    private let autoOpen: Bool
    private let refuse: Bool

    init(autoOpen: Bool, refuse: Bool) {
        self.autoOpen = autoOpen
        self.refuse = refuse
    }

    func start(url: URL) -> AsyncStream<TransportEvent> {
        var captured: AsyncStream<TransportEvent>.Continuation!
        let stream = AsyncStream<TransportEvent>(bufferingPolicy: .unbounded) { captured = $0 }
        lock.lock()
        _url = url
        continuation = captured
        lock.unlock()
        if refuse {
            captured.yield(.closed(code: 1006, reason: "refused"))
            captured.finish()
        } else if autoOpen {
            captured.yield(.opened)
        }
        return stream
    }

    func send(text: String) {
        lock.lock()
        sentFrames.append(text)
        lock.unlock()
    }

    func close(code: Int) {
        lock.lock()
        if _closeCode == nil { _closeCode = code }
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.finish()
    }

    // MARK: Test side

    var url: URL? {
        lock.lock()
        defer { lock.unlock() }
        return _url
    }

    /// The code the client closed with, or nil while it has not closed.
    var clientCloseCode: Int? {
        lock.lock()
        defer { lock.unlock() }
        return _closeCode
    }

    /// Raw frames the client sent.
    var frames: [String] {
        lock.lock()
        defer { lock.unlock() }
        return sentFrames
    }

    /// Parsed messages the client sent.
    var sent: [[String: Any]] {
        frames.compactMap { frame in
            (try? JSONSerialization.jsonObject(with: Data(frame.utf8), options: [])) as? [String: Any]
        }
    }

    func sent(_ type: String) -> [[String: Any]] {
        sent.filter { $0["type"] as? String == type }
    }

    func open() {
        lock.lock()
        let c = continuation
        lock.unlock()
        c?.yield(.opened)
    }

    /// Deliver a server message.
    func push(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: []),
              let text = String(data: data, encoding: .utf8) else {
            XCTFail("message is not JSON")
            return
        }
        pushRaw(text)
    }

    func pushRaw(_ text: String) {
        lock.lock()
        let c = continuation
        lock.unlock()
        c?.yield(.text(text))
    }

    /// The server (or the network) ends the connection.
    func serverClose(_ code: Int, reason: String = "") {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.yield(.closed(code: code, reason: reason))
        c?.finish()
    }
}

/// Hands out transports and remembers them in order.
final class FakeServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [FakeTransport] = []
    private var _autoOpen = true
    private var _refuse = false

    var autoOpen: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _autoOpen }
        set { lock.lock(); _autoOpen = newValue; lock.unlock() }
    }

    /// New connections fail at once, as when the host cannot be reached.
    var refuse: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _refuse }
        set { lock.lock(); _refuse = newValue; lock.unlock() }
    }

    func makeTransport() -> SignalingTransport {
        lock.lock()
        let t = FakeTransport(autoOpen: _autoOpen, refuse: _refuse)
        _transports.append(t)
        lock.unlock()
        return t
    }

    var transports: [FakeTransport] {
        lock.lock()
        defer { lock.unlock() }
        return _transports
    }

    /// Wait for the n-th connection (0-based) to exist.
    func transport(_ index: Int, file: StaticString = #filePath, line: UInt = #line) async -> FakeTransport? {
        let ok = await waitUntil("connection #\(index)", file: file, line: line) { self.transports.count > index }
        return ok ? transports[index] : nil
    }
}

// MARK: - Media and PeerConnection

final class FakeLocalMedia: LocalMediaHandle, @unchecked Sendable {
    let kind: TrackKind
    private let lock = NSLock()
    private var _enabled = true
    private var _stopped = false
    private var _ended = false

    init(_ kind: TrackKind, ended: Bool = false) {
        self.kind = kind
        self._ended = ended
    }

    var isEnded: Bool { lock.lock(); defer { lock.unlock() }; return _ended }
    var isEnabled: Bool { lock.lock(); defer { lock.unlock() }; return _enabled }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return _stopped }

    func setEnabled(_ enabled: Bool) {
        lock.lock()
        _enabled = enabled
        lock.unlock()
    }

    func stop() {
        lock.lock()
        _stopped = true
        lock.unlock()
    }
}

final class FakeRemoteMedia: RemoteMediaHandle, @unchecked Sendable {
    let kind: TrackKind
    let transceiver: TransceiverID

    init(kind: TrackKind, transceiver: TransceiverID) {
        self.kind = kind
        self.transceiver = transceiver
    }
}

struct FakeFailure: Error {}

final class FakePeer: PeerConnectionAdapter, @unchecked Sendable {
    struct Transceiver {
        let id: TransceiverID
        let kind: TrackKind
        /// Created by addSendTransceiver; such a transceiver must never be used for receiving and vice versa.
        let createdForSend: Bool
        var direction: TransceiverDirection
        var track: FakeLocalMedia?
        var encodings: [SendEncoding]
        var mid: String?
    }

    private let lock = NSLock()
    private var handler: (@Sendable (PeerEvent) -> Void)?
    private var _transceivers: [Transceiver] = []
    private var _iceServers: [WireIceServer]
    private var _iceServerHistory: [[WireIceServer]] = []
    private var _localOffer = false
    private var _remote = false
    private var _ice: IceState = .new
    private var _offers: [Bool] = []
    private var _rollbacks = 0
    private var _closed = false
    private var _candidates: [WireCandidate] = []
    private var _stats: [StatEntry] = []
    private var _failCreateOffer = false
    private var _log: [String] = []

    init(iceServers: [WireIceServer]) {
        _iceServers = iceServers
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: Test side

    var transceivers: [Transceiver] { locked { _transceivers } }
    var iceServers: [WireIceServer] { locked { _iceServers } }
    /// ICE restart flag of every createOffer call, in order.
    var offers: [Bool] { locked { _offers } }
    var rollbacks: Int { locked { _rollbacks } }
    var isClosed: Bool { locked { _closed } }
    var addedCandidates: [WireCandidate] { locked { _candidates } }
    /// Order of the calls that matter for sequencing checks.
    var callLog: [String] { locked { _log } }
    var failCreateOffer: Bool {
        get { locked { _failCreateOffer } }
        set { locked { _failCreateOffer = newValue } }
    }

    func setStats(_ entries: [StatEntry]) { locked { _stats = entries } }

    func transceiver(mid: String) -> Transceiver? { locked { _transceivers.first { $0.mid == mid } } }

    /// Simulate the PeerConnection reporting something.
    func emit(_ event: PeerEvent) {
        let h: (@Sendable (PeerEvent) -> Void)? = locked {
            if case .iceState(let s) = event { _ice = s }
            return handler
        }
        h?(event)
    }

    // MARK: PeerConnectionAdapter

    func setEventHandler(_ handler: @escaping @Sendable (PeerEvent) -> Void) {
        locked { self.handler = handler }
    }

    func addSendTransceiver(track: LocalMediaHandle, encodings: [SendEncoding]) throws -> TransceiverID {
        locked {
            let id = _transceivers.count + 1
            _transceivers.append(Transceiver(
                id: id, kind: track.kind, createdForSend: true, direction: .sendOnly,
                track: track as? FakeLocalMedia, encodings: encodings, mid: nil))
            return id
        }
    }

    func addRecvTransceiver(kind: TrackKind) throws -> TransceiverID {
        locked {
            let id = _transceivers.count + 1
            _transceivers.append(Transceiver(
                id: id, kind: kind, createdForSend: false, direction: .recvOnly, track: nil, encodings: [], mid: nil))
            return id
        }
    }

    private func index(_ id: TransceiverID) -> Int? {
        _transceivers.firstIndex { $0.id == id }
    }

    func setDirection(_ id: TransceiverID, _ direction: TransceiverDirection) {
        locked {
            if let i = index(id) { _transceivers[i].direction = direction }
        }
    }

    func replaceTrack(_ id: TransceiverID, track: LocalMediaHandle?) {
        locked {
            if let i = index(id) { _transceivers[i].track = track as? FakeLocalMedia }
        }
    }

    func setMaxBitrates(_ id: TransceiverID, _ bitrates: [Int?]) {
        locked {
            guard let i = index(id) else { return }
            let old = _transceivers[i].encodings
            var updated: [SendEncoding] = []
            for (n, e) in old.enumerated() {
                let bps = n < bitrates.count ? bitrates[n] : e.maxBitrateBps
                updated.append(SendEncoding(rid: e.rid, maxBitrateBps: bps, scaleResolutionDownBy: e.scaleResolutionDownBy))
            }
            _transceivers[i].encodings = updated
        }
    }

    func mid(of id: TransceiverID) -> String? {
        locked { index(id).flatMap { _transceivers[$0].mid } }
    }

    func receiverTrack(of id: TransceiverID) -> RemoteMediaHandle? {
        locked {
            guard let i = index(id) else { return nil }
            return FakeRemoteMedia(kind: _transceivers[i].kind, transceiver: id)
        }
    }

    var hasLocalOffer: Bool { locked { _localOffer } }
    var hasRemoteDescription: Bool { locked { _remote } }
    var iceState: IceState { locked { _ice } }

    func createOffer(iceRestart: Bool) async throws -> String {
        let (fail, n): (Bool, Int) = locked {
            if _failCreateOffer { return (true, 0) }
            _offers.append(iceRestart)
            _log.append(iceRestart ? "createOffer(iceRestart)" : "createOffer")
            return (false, _offers.count)
        }
        if fail { throw FakeFailure() }
        // Looks like SDP on purpose: the logging tests check that it is never printed.
        return "v=0\r\no=- \(n) 2 IN IP4 127.0.0.1\r\na=ice-ufrag:fake\r\na=ice-pwd:fakepassword\(n)\r\n"
    }

    func setLocalOffer(_ sdp: String) async throws {
        locked {
            // Like a real PeerConnection, mids are assigned when the local description is set.
            for i in _transceivers.indices where _transceivers[i].mid == nil {
                _transceivers[i].mid = String(i)
            }
            _localOffer = true
            _log.append("setLocalOffer")
        }
    }

    func rollback() async throws {
        locked {
            _localOffer = false
            _rollbacks += 1
            _log.append("rollback")
        }
    }

    func setRemoteAnswer(_ sdp: String) async throws {
        locked {
            _localOffer = false
            _remote = true
            _log.append("setRemoteAnswer")
        }
    }

    func addIceCandidate(_ candidate: WireCandidate) async throws {
        locked { _candidates.append(candidate) }
    }

    func setIceServers(_ servers: [WireIceServer]) -> Bool {
        locked {
            _iceServers = servers
            _iceServerHistory.append(servers)
            _log.append("setIceServers")
        }
        return true
    }

    func stats() async throws -> [StatEntry] {
        locked { _stats }
    }

    func close() {
        locked { _closed = true }
    }
}

/// Hands out fake PeerConnections and remembers them in order.
final class FakePeerFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var _peers: [FakePeer] = []

    func make(_ iceServers: [WireIceServer]) -> PeerConnectionAdapter {
        let peer = FakePeer(iceServers: iceServers)
        lock.lock()
        _peers.append(peer)
        lock.unlock()
        return peer
    }

    var peers: [FakePeer] {
        lock.lock()
        defer { lock.unlock() }
        return _peers
    }
}

// MARK: - Events and logs

/// Collects the engine's events.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [EngineEvent] = []

    init(_ stream: AsyncStream<SequencedEvent>) {
        Task {
            for await e in stream {
                self.lock.lock()
                self._events.append(e.event)
                self.lock.unlock()
            }
        }
    }

    var events: [EngineEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    /// Short names of the events so far, e.g. `["session", "participantJoined(user-7)"]`.
    var names: [String] { events.map { EventLog.name($0) } }

    func count(_ prefix: String) -> Int { names.filter { $0.hasPrefix(prefix) }.count }

    func wait(_ prefix: String, count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil("event \(prefix) x\(count)", file: file, line: line) { self.count(prefix) >= count }
    }

    static func name(_ e: EngineEvent) -> String {
        switch e {
        case .stateChanged(let s): return "state(\(s.rawValue))"
        case .session(let s): return "session(\(s.participantSid),resumed=\(s.resumed))"
        case .participantJoined(let p): return "participantJoined(\(p.identity))"
        case .participantUpdated(let p): return "participantUpdated(\(p.identity))"
        case .participantLeft(let identity, let reason): return "participantLeft(\(identity),\(reason ?? "-"))"
        case .localTrackPublished(let info, _): return "localTrackPublished(\(info.sid))"
        case .localTrackUnpublished(let sid): return "localTrackUnpublished(\(sid))"
        case .trackPublished(_, let info): return "trackPublished(\(info.sid))"
        case .trackUnpublished(_, let sid): return "trackUnpublished(\(sid))"
        case .trackSubscribed(_, let sid, _): return "trackSubscribed(\(sid))"
        case .trackUnsubscribed(_, let sid): return "trackUnsubscribed(\(sid))"
        case .trackMuted(let identity, let sid, let muted): return "trackMuted(\(identity ?? "local"),\(sid),\(muted))"
        case .localTrackMuted(let sid, let muted, let byServer, let byPublisher):
            return "trackMuted(local,\(sid),\(muted)) server=\(byServer) publisher=\(byPublisher)"
        case .moderation(let identity, let sid, let state, let category, let action, _, let reason, let resumesAt):
            if state == .paused || state == .resumed {
                let at = resumesAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-"
                return "moderation(\(identity ?? "local"),\(sid),\(state.rawValue),\(reason ?? "-"),\(at))"
            }
            return "moderation(\(identity ?? "local"),\(sid),\(state.rawValue),\(category.rawValue),\(action.rawValue))"
        case .publicationModeration(_, let sid, let state, _, let pause):
            if let pause = pause { return "publicationModeration(\(sid),\(state.rawValue),\(pause.reason))" }
            return "publicationModeration(\(sid),\(state.rawValue))"
        case .moderationStatus(let s): return "moderationStatus(\(s.available),\(s.failMode.rawValue),\(s.processedIn ?? "-"))"
        case .trackModerationStatus(let identity, let sid, let state, let reason, let failMode):
            return "trackModerationStatus(\(identity ?? "local"),\(sid),\(state.rawValue),\(reason ?? "-"),\(failMode.rawValue))"
        case .subscriptionState(_, let sid, let subscribed, let quality, let priority):
            return "subscriptionState(\(sid),\(subscribed),\(quality.rawValue),\(priority))"
        case .trackPaused(_, let sid, let reason): return "trackPaused(\(sid),\(reason))"
        case .trackResumed(_, let sid, let reason): return "trackResumed(\(sid),\(reason))"
        case .reconnecting(let attempt, let delayMs): return "reconnecting(\(attempt),\(delayMs))"
        case .reconnected(let resumed): return "reconnected(\(resumed))"
        case .disconnected(let reason, let error): return "disconnected(\(reason.rawValue),\(error?.code.rawValue ?? "-"))"
        case .connectionQuality(let q): return "connectionQuality(\(q.rawValue))"
        case .rateLimited(let ms): return "rateLimited(\(ms.map { String($0) } ?? "-"))"
        case .limitExceeded(let limit, _): return "limitExceeded(\(limit))"
        }
    }
}

/// Collects log lines.
final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []

    func logger(_ level: LogLevel) -> PurpleumeLogger {
        PurpleumeLogger(level: level) { [weak self] _, line in
            guard let self = self else { return }
            self.lock.lock()
            self._lines.append(line)
            self.lock.unlock()
        }
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _lines
    }

    var text: String { lines.joined(separator: "\n") }
}

// MARK: - Tokens and messages

enum Fixture {
    /// An unsigned token with the given claims. The signature is irrelevant on the client.
    static func token(region: String? = "sjc", room: String? = "standup", exp: Double? = nil, extra: [String: Any] = [:]) -> String {
        func b64(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        var claims: [String: Any] = ["iss": "key_test", "aud": "rtc", "sub": "user-42"]
        if let region = region { claims["region"] = region }
        if let room = room { claims["room"] = room }
        if let exp = exp { claims["exp"] = exp }
        for (k, v) in extra { claims[k] = v }
        let header = try! JSONSerialization.data(withJSONObject: ["alg": "EdDSA", "typ": "JWT"], options: [.sortedKeys])
        let payload = try! JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        return b64(header) + "." + b64(payload) + ".c2lnbmF0dXJlLXNpZ25hdHVyZQ"
    }

    static let iceServers: [[String: Any]] = [
        ["urls": ["stun:turn.sjc.purpleume.com:3478"]],
        [
            "urls": ["turn:turn.sjc.purpleume.com:3478?transport=udp"],
            "username": "1794787200:pa_local",
            "credential": "turn-credential-secret",
        ],
    ]

    static func track(_ sid: String, kind: String = "video", source: String = "camera", muted: Bool = false,
                      moderation: String = "clear", action: String? = nil, pause: [String: Any]? = nil,
                      layers: [[String: Any]]? = nil) -> [String: Any] {
        var t: [String: Any] = ["sid": sid, "kind": kind, "source": source, "muted": muted, "moderation": moderation]
        if let action = action { t["moderationAction"] = action }
        if let pause = pause { t["moderationPause"] = pause }
        if let layers = layers { t["layers"] = layers }
        return t
    }

    static func participant(_ sid: String, _ identity: String, tracks: [[String: Any]] = []) -> [String: Any] {
        ["sid": sid, "identity": identity, "name": identity.uppercased(), "joinedAt": "2026-11-15T09:00:02Z", "tracks": tracks]
    }

    static func joined(
        replyTo: Int,
        sid: String = "pa_local",
        resumed: Bool = false,
        participants: [[String: Any]] = [],
        grants: [String: Any] = ["publish": true, "subscribe": true, "sources": ["camera", "microphone", "screen"]],
        resumeToken: String = "rt_0123456789abcdef0123456789abcdef",
        iceServers: [[String: Any]] = Fixture.iceServers,
        moderation: [String: Any] = ["enabled": true, "available": true, "failMode": "open"],
        maxCameraBitrate: Int = 1_500_000,
        maxResolution: String? = nil
    ) -> [String: Any] {
        var limits: [String: Any] = [
            "maxPublishTracks": 4, "maxSubscribeTracks": 50, "maxParticipants": 50,
            "maxCameraBitrate": maxCameraBitrate, "maxScreenBitrate": 2_500_000, "maxMessageBytes": 65536,
        ]
        if let maxResolution = maxResolution { limits["maxResolution"] = maxResolution }
        return [
            "type": "joined",
            "replyTo": replyTo,
            "resumed": resumed,
            "participant": ["sid": sid, "identity": "user-42", "name": "Aiko", "grants": grants],
            "room": ["name": "standup", "sid": "rm_1"],
            "region": "sjc",
            "iceServers": iceServers,
            "participants": participants,
            "limits": limits,
            "resumeToken": resumeToken,
            "resumeWindowMs": 60000,
            "pingIntervalMs": 10000,
            "moderation": moderation,
        ]
    }

    /// Contents of a fixture file copied from docs/protocol.md.
    static func file(_ name: String) throws -> String {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") else {
            throw PurpleumeError(.internal, "fixture \(name).json is missing from the test bundle")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
}

extension Dictionary where Key == String, Value == Any {
    var id: Int { self["id"] as? Int ?? -1 }
    func strings(_ key: String, _ field: String) -> [String] {
        (self[key] as? [[String: Any]] ?? []).compactMap { $0[field] as? String }
    }
    func entries(_ key: String) -> [[String: Any]] {
        self[key] as? [[String: Any]] ?? []
    }
}
