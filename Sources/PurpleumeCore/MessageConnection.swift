import Foundation

/// State of the messages of a room.
public enum MessagesState: String, Sendable {
    /// Not asked for (`ConnectOptions.messages`), or the room ended.
    case off
    /// Being connected, for the first time or again. Messages that others send meanwhile do not
    /// reach this participant.
    case connecting
    /// Messages are sent and received.
    case open
    /// The server offers no messages for this session.
    case unavailable
}

/// Sender of a message, as the server knows them.
public struct MessageSender: Equatable, Sendable {
    public let sid: String
    public let identity: String

    public init(sid: String, identity: String) {
        self.sid = sid
        self.identity = identity
    }
}

/// Result of sending a message.
public struct SentMessage: Equatable, Sendable {
    /// How many participants the server queued the message for: those with messages open. It does
    /// not say that they read it.
    public let recipients: Int
}

/// A message as it came in.
public struct IncomingMessage: Equatable, Sendable {
    public let payload: String
    public let topic: String?
    /// `nil`: sent through the REST API.
    public let from: MessageSender?
    /// When the server accepted it.
    public let sentAt: Date
}

/// The messages of a room (docs/data.md): a WebSocket of their own next to the call. The Web
/// SDK's `messages.ts` is the model.
///
/// It knows nothing of the room. The engine only tells it what happens to the call (`update`,
/// `pause`, `probe`, `stop`): those calls neither wait nor fail, and are handled in order.
/// Frames are never logged: they contain the payload and the ticket.
public actor MessageConnection {
    private static let helloTimeoutMs = 10_000
    private static let ackTimeoutMs = 10_000
    /// How long a send waits for a connection that is being opened (#234).
    private static let openWaitMs = 10_000
    private static let probeTimeoutMs = 5_000
    private static let firstDelayMs = 500
    private static let maxDelayMs = 30_000
    /// A connection that held this long starts the backoff over.
    private static let stableMs: Double = 10_000
    private static let maxTo = 16
    /// Messages kept for a slow consumer; then the oldest are dropped.
    public static let bufferedMessages = 256

    private enum Command: Sendable {
        case update(rtcURL: URL, participantSid: String, offer: WireDataOffer?)
        case pause
        case probe
        case stop
    }

    private struct Link {
        let id: Int
        let transport: SignalingTransport
        let pump: Task<Void, Never>
    }

    private struct Pending {
        let continuation: CheckedContinuation<SentMessage, Error>
        let timer: Task<Void, Never>
    }

    private struct Opening {
        let continuation: CheckedContinuation<Bool, Never>
        let timer: Task<Void, Never>
    }

    /// Changes of the state, which starts as `connecting`. Ends after `off`.
    public nonisolated let states: AsyncStream<MessagesState>
    /// What arrives. Bounded (`bufferedMessages`).
    public nonisolated let messages: AsyncStream<IncomingMessage>

    private nonisolated let stateSink: AsyncStream<MessagesState>.Continuation
    private nonisolated let messageSink: AsyncStream<IncomingMessage>.Continuation
    private nonisolated let commands: AsyncStream<Command>.Continuation
    private let makeTransport: @Sendable () -> SignalingTransport
    private let scheduler: Scheduler
    private let log: PurpleumeLogger

    private var state = MessagesState.connecting
    private var url: URL?
    private var sid = ""
    private var ticket: String?
    private var maxPayload = 4096
    /// The connection in use. Events of an older one are ignored.
    private var link: Link?
    private var nextLinkId = 0
    private var canSend = true
    private var nextId = 1
    private var attempt = 0
    private var openedAt: Double = 0
    private var lastReceivedAt: Double = 0
    private var lastTick: Double = 0
    private var countFrom: Double = 0
    /// The call is away: no new attempts until it is back.
    private var paused = false
    private var stopped = false
    private var pending: [Int: Pending] = [:]
    /// Sends that wait for the connection being opened (#234), by a number of their own.
    private var opening: [Int: Opening] = [:]
    private var nextOpeningId = 0
    /// The connection of this session has been open once.
    private var opened = false
    private var retryTimer: Task<Void, Never>?
    private var helloTimer: Task<Void, Never>?
    private var probeTimer: Task<Void, Never>?
    private var pingTimer: Task<Void, Never>?

    init(makeTransport: @escaping @Sendable () -> SignalingTransport, scheduler: Scheduler, logger: PurpleumeLogger) {
        self.makeTransport = makeTransport
        self.scheduler = scheduler
        self.log = logger
        var states: AsyncStream<MessagesState>.Continuation!
        self.states = AsyncStream(bufferingPolicy: .unbounded) { states = $0 }
        self.stateSink = states
        var messages: AsyncStream<IncomingMessage>.Continuation!
        self.messages = AsyncStream(bufferingPolicy: .bufferingNewest(MessageConnection.bufferedMessages)) { messages = $0 }
        self.messageSink = messages
        var commands: AsyncStream<Command>.Continuation!
        let queue = AsyncStream<Command>(bufferingPolicy: .unbounded) { commands = $0 }
        self.commands = commands
        Task { [weak self] in
            for await command in queue { await self?.handle(command) }
        }
    }

    deinit {
        commands.finish()
        stateSink.finish()
        messageSink.finish()
        link?.transport.close(code: 1000)
    }

    // MARK: What happens to the call

    /// The call is (again) connected: `joined` came from `rtcURL` for the session `participantSid`.
    nonisolated func update(rtcURL: URL, participantSid: String, offer: WireDataOffer?) {
        commands.yield(.update(rtcURL: rtcURL, participantSid: participantSid, offer: offer))
    }

    /// The call lost its connection. An open socket is kept: it may outlive that.
    nonisolated func pause() { commands.yield(.pause) }

    /// Find out now whether the socket is still there.
    nonisolated func probe() { commands.yield(.probe) }

    /// The call has ended.
    nonisolated func stop() { commands.yield(.stop) }

    private func handle(_ command: Command) {
        guard !stopped else { return }
        switch command {
        case .update(let rtcURL, let participantSid, let offer):
            updated(rtcURL, participantSid, offer)
        case .pause:
            paused = true
            settleOpening(false)
            retryTimer?.cancel()
            retryTimer = nil
        case .probe:
            probeNow()
        case .stop:
            drop(close: true)
            stopped = true
            setState(.off)
            stateSink.finish()
            messageSink.finish()
            commands.finish()
        }
    }

    private func updated(_ rtcURL: URL, _ participantSid: String, _ offer: WireDataOffer?) {
        paused = false
        guard let newTicket = offer?.ticket, !newTicket.isEmpty, let newURL = Self.dataURL(rtcURL) else {
            ticket = nil
            drop(close: true)
            setState(.unavailable)
            return
        }
        let same = link != nil && newURL == url && participantSid == sid
        url = newURL
        sid = participantSid
        ticket = newTicket
        maxPayload = offer?.maxPayloadBytes ?? 4096
        if same {
            // The session was resumed: the network has probably changed under us.
            probeNow()
            return
        }
        drop(close: true)
        attempt = 0
        opened = false
        connect()
    }

    private func probeNow() {
        guard link != nil, state == .open, probeTimer == nil else { return }
        ping()
        // Whatever arrives stops the timer (receive).
        probeTimer = after(Self.probeTimeoutMs, .messagesProbe) { $0.lost(1006, givenUp: "no answer") }
    }

    // MARK: Sending

    /// Send a message and wait until the server has accepted it. Throws `PurpleumeError`.
    func send(_ payload: String, topic: String?, to: [String]?) async throws -> SentMessage {
        func invalid(_ message: String) -> PurpleumeError { PurpleumeError(.invalidRequest, message, retryable: false) }
        if payload.isEmpty { throw invalid("the payload must not be empty") }
        if payload.utf8.count > maxPayload { throw invalid("the payload is longer than \(maxPayload) bytes") }
        if let topic = topic, !Self.isTopic(topic) { throw invalid("a topic has 1 to 64 letters, digits or _ . : -") }
        if let to = to, !(1...Self.maxTo).contains(to.count) { throw invalid("\"to\" names 1 to \(Self.maxTo) identities") }
        if state == .connecting && !opened && !stopped && !paused {
            // Being opened for the first time in this session (right after `joined`): wait for it
            // a moment rather than fail. After a break the send fails at once, as before
            // (docs/data.md section 6). Nothing was sent yet, so this cannot deliver a message twice.
            guard await waitForOpen() else { throw PurpleumeError(.notConnected, "messages are not connected") }
            return try await send(payload, topic: topic, to: to)
        }
        guard link != nil, state == .open else { throw PurpleumeError(.notConnected, "messages are not connected") }
        guard canSend else { throw PurpleumeError(.forbidden, "the token does not allow sending messages", retryable: false) }

        let id = takeId()
        var message: [String: Any] = ["type": "message", "id": id, "payload": payload]
        if let topic = topic { message["topic"] = topic }
        if let to = to { message["to"] = to }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<SentMessage, Error>) in
            let timer = after(Self.ackTimeoutMs, .messagesAck) {
                $0.settle(id, .failure(PurpleumeError(.timeout, "the server did not confirm the message; it may have been delivered")))
            }
            pending[id] = Pending(continuation: c, timer: timer)
            transmit(message)
        }
    }

    /// Wait until the state leaves `connecting`, the call ends or is lost, or `openWaitMs` pass.
    /// `true`: it became `open`.
    private func waitForOpen() async -> Bool {
        nextOpeningId += 1
        let id = nextOpeningId
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let timer = after(Self.openWaitMs, .messagesOpenWait) { $0.settleOpening(id, false) }
            opening[id] = Opening(continuation: c, timer: timer)
        }
    }

    private func settleOpening(_ id: Int, _ open: Bool) {
        guard let o = opening.removeValue(forKey: id) else { return }
        o.timer.cancel()
        o.continuation.resume(returning: open)
    }

    private func settleOpening(_ open: Bool) {
        for id in Array(opening.keys).sorted() { settleOpening(id, open) }
    }

    private func settle(_ id: Int, _ result: Result<SentMessage, Error>) {
        guard let p = pending.removeValue(forKey: id) else { return }
        p.timer.cancel()
        p.continuation.resume(with: result)
    }

    private func takeId() -> Int {
        defer { nextId += 1 }
        return nextId
    }

    private func ping() {
        transmit(["type": "ping", "id": takeId()])
    }

    private func transmit(_ message: [String: Any]) {
        guard let link = link,
              let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        link.transport.send(text: String(decoding: data, as: UTF8.self))
    }

    // MARK: The connection

    private func connect() {
        guard !stopped, !paused, ticket != nil, let url = url else { return }
        retryTimer?.cancel()
        retryTimer = nil
        setState(.connecting)
        nextId = 1
        nextLinkId += 1
        let id = nextLinkId
        let transport = makeTransport()
        let events = transport.start(url: url)
        let pump = Task { [weak self] in
            for await event in events { await self?.transportEvent(id, event) }
        }
        link = Link(id: id, transport: transport, pump: pump)
        helloTimer = after(Self.helloTimeoutMs, .messagesHello) { $0.lost(1006, givenUp: "not ready in time") }
    }

    private func transportEvent(_ id: Int, _ event: TransportEvent) {
        guard link?.id == id else { return }
        switch event {
        case .opened: transmit(["type": "hello", "participantSid": sid, "ticket": ticket ?? ""])
        case .text(let frame): receive(frame)
        case .closed(let code, _): lost(code == 0 ? 1006 : code, givenUp: nil)
        }
    }

    private func receive(_ frame: String) {
        guard let m = (try? JSONSerialization.jsonObject(with: Data(frame.utf8))) as? [String: Any] else { return }
        lastReceivedAt = scheduler.nowMs()
        probeTimer?.cancel()
        probeTimer = nil
        switch m["type"] as? String {
        case "ready": ready(m)
        case "message": incoming(m)
        case "ack":
            guard let id = m["replyTo"] as? Int else { return }
            settle(id, .success(SentMessage(recipients: m["recipients"] as? Int ?? 0)))
        case "error":
            guard let id = m["replyTo"] as? Int else { return }
            settle(id, .failure(Self.refusal(m)))
        default: break // pong, or something newer than this SDK
        }
    }

    private static func refusal(_ m: [String: Any]) -> PurpleumeError {
        let code = m["code"] as? String
        let text = m["message"] as? String
        // "Nobody addressed is in the room" has a name of its own here; the signaling `not_found`
        // means something else.
        if code == "not_found" { return PurpleumeError(.notFound, text ?? "nobody addressed is in the room") }
        return PurpleumeError.fromWire(code: code, message: text, retryAfter: (m["retryAfter"] as? Double).map { min($0, 86_400) })
    }

    private func ready(_ m: [String: Any]) {
        guard state != .open else { return }
        helloTimer?.cancel()
        helloTimer = nil
        canSend = m["canSend"] as? Bool != false
        openedAt = scheduler.nowMs()
        lastTick = openedAt
        countFrom = openedAt
        let interval = m["pingIntervalMs"] as? Int ?? 0
        schedulePing(interval > 0 ? min(interval, 600_000) : 25_000)
        setState(.open)
    }

    private func incoming(_ m: [String: Any]) {
        guard let payload = m["payload"] as? String else { return }
        var from: MessageSender?
        if let f = m["from"] as? [String: Any], let sid = f["sid"] as? String, let identity = f["identity"] as? String {
            from = MessageSender(sid: sid, identity: identity)
        }
        let sentAt = (m["sentAt"] as? String).flatMap(Self.date)
        messageSink.yield(IncomingMessage(
            payload: payload, topic: m["topic"] as? String, from: from,
            sentAt: sentAt ?? Date(timeIntervalSince1970: scheduler.nowMs() / 1000)))
    }

    private func schedulePing(_ intervalMs: Int) {
        pingTimer = after(intervalMs, .messagesPing) { $0.pingTick(intervalMs) }
    }

    private func pingTick(_ intervalMs: Int) {
        // Silence counts only while this timer runs on time: a suspended app hears nothing.
        let now = scheduler.nowMs()
        let interval = Double(intervalMs)
        if now - lastTick > interval * 1.5 { countFrom = now }
        lastTick = now
        if now - max(lastReceivedAt, countFrom) >= 2 * interval {
            lost(1006, givenUp: "no response")
            return
        }
        ping()
        schedulePing(intervalMs)
    }

    /// The socket is gone, or (with `givenUp`) given up by us.
    private func lost(_ code: Int, givenUp: String?) {
        let stable = state == .open && scheduler.nowMs() - openedAt >= Self.stableMs
        log.info("messages: connection closed (\(code))" + (givenUp.map { ": " + $0 } ?? ""))
        drop(close: givenUp != nil)
        if stable { attempt = 0 }
        if Self.retries(code) {
            setState(.connecting)
            retry()
        } else {
            // The next `joined` brings a new ticket, or the call is ending.
            ticket = nil
            setState(.unavailable)
        }
    }

    private func retry() {
        guard !paused else { return }
        attempt += 1
        let wait = backoffDelay(
            attempt: attempt, initialDelayMs: Self.firstDelayMs, maxDelayMs: Self.maxDelayMs, random: scheduler.random())
        retryTimer = after(wait, .messagesRetry) { $0.connect() }
    }

    /// Let go of the socket and of everything that waits for it.
    private func drop(close: Bool) {
        for timer in [retryTimer, helloTimer, probeTimer, pingTimer] { timer?.cancel() }
        retryTimer = nil
        helloTimer = nil
        probeTimer = nil
        pingTimer = nil
        let old = link
        link = nil
        old?.pump.cancel()
        if close { old?.transport.close(code: 1000) }
        for id in Array(pending.keys) {
            settle(id, .failure(PurpleumeError(.connectionFailed, "the connection for messages was lost; the message may have been delivered")))
        }
    }

    private func setState(_ next: MessagesState) {
        guard state != next else { return }
        state = next
        stateSink.yield(next)
        if next == .open { opened = true }
        if next != .connecting { settleOpening(next == .open) }
    }

    // MARK: Timers

    private func after(_ ms: Int, _ tag: SleepTag, _ body: @escaping @Sendable (isolated MessageConnection) -> Void) -> Task<Void, Never> {
        let clock = scheduler
        return Task { [weak self] in
            do {
                try await clock.sleep(ms: ms, tag: tag)
            } catch {
                return
            }
            await self?.elapsed(body)
        }
    }

    private func elapsed(_ body: @Sendable (isolated MessageConnection) -> Void) {
        // Runs in the timer's task: when that was cancelled after its sleep, it is stale.
        if !Task.isCancelled { body(self) }
    }

    // MARK: Rules

    /// `/data` next to the signaling path on the same host (docs/data.md section 2): a trailing
    /// `/rtc` is replaced, any other path is kept as a prefix (`wss://h/proxy` gives
    /// `wss://h/proxy/data`), the same rule as the Go SDK.
    static func dataURL(_ rtcURL: URL) -> URL? {
        guard var c = URLComponents(url: rtcURL, resolvingAgainstBaseURL: false) else { return nil }
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/rtc") { path.removeLast(4) }
        c.percentEncodedPath = path + "/data"
        c.percentEncodedQuery = "v=1"
        c.fragment = nil
        return c.url
    }

    /// Whether to connect again by ourselves after this close code; otherwise the next `joined`
    /// decides (docs/data.md section 6).
    private static func retries(_ code: Int) -> Bool {
        [4002, 4404, 4408, 4413, 4503].contains(code) || !(4000...4999).contains(code)
    }

    private static func isTopic(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || "_.:-".unicodeScalars.contains($0))
        }
    }

    /// RFC 3339, with or without a fraction.
    private static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
