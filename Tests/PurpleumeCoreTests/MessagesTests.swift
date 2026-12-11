import Foundation
import XCTest
@testable import PurpleumeCore

// The messages of a room (docs/data.md), and that they leave the call alone:
// sdk/js/test/messages.test.ts, ported.

/// What the connection for messages reported, in order.
private final class MessageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _states: [MessagesState] = []
    private var _messages: [IncomingMessage] = []

    init(_ connection: MessageConnection, readMessages: Bool = true) {
        let states = connection.states
        let messages = connection.messages
        Task { for await s in states { self.locked { self._states.append(s) } } }
        if readMessages {
            Task { for await m in messages { self.locked { self._messages.append(m) } } }
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var states: [MessagesState] { locked { _states } }
    var state: MessagesState { states.last ?? .connecting }
    var messages: [IncomingMessage] { locked { _messages } }
}

final class MessagesTests: EngineTestCase {
    private var log: MessageLog!

    private func offer(_ ticket: String = "ticket-1") -> [String: Any] { ["ticket": ticket, "maxPayloadBytes": 4096] }
    private var data: [FakeTransport] { server.transports.filter { $0.url?.path.hasSuffix("/data") == true } }
    private var rtc: [FakeTransport] { server.transports.filter { $0.url?.path.hasSuffix("/rtc") == true } }

    /// Connect with messages on; `offer` is `joined.data`.
    private func connectWithMessages(_ offer: Any?, participants: [[String: Any]] = [], grants: [String: Any]? = nil, readMessages: Bool = true) async throws {
        try makeEngine(options: EngineOptions(messages: true), logLevel: .debug)
        let engine = self.engine!
        log = MessageLog(try XCTUnwrap(engine.messages), readMessages: readMessages)
        let outcome = Outcome { try await engine.connect() }
        try await completeJoin(0, participants: participants, grants: grants, data: offer)
        _ = try await outcome.value()
    }

    /// Answer `hello` on the n-th connection for messages.
    @discardableResult
    private func ready(_ index: Int, canSend: Bool = true, line: UInt = #line) async throws -> FakeTransport {
        await waitUntil("hello on /data #\(index)", line: line) { self.data.count > index && !self.data[index].sent("hello").isEmpty }
        guard data.count > index else { throw TestTimeout() }
        data[index].push(["type": "ready", "canSend": canSend, "pingIntervalMs": 25_000])
        await reach(.open, line: line)
        return data[index]
    }

    private func open(participants: [[String: Any]] = []) async throws -> FakeTransport {
        try await connectWithMessages(offer(), participants: participants)
        return try await ready(0)
    }

    private func reach(_ state: MessagesState, line: UInt = #line) async {
        await waitUntil("messages \(state.rawValue)", line: line) { self.log.state == state }
    }

    /// Start sending and wait until the frame is on the wire.
    private func sending(_ t: FakeTransport, _ payload: String, topic: String? = nil, to: [String]? = nil) async throws -> (Outcome<SentMessage>, [String: Any]) {
        let engine = self.engine!
        let before = t.sent("message").count
        let outcome = Outcome { try await engine.sendMessage(payload, topic: topic, to: to) }
        await waitUntil("the message to be sent") { t.sent("message").count > before }
        return (outcome, try XCTUnwrap(t.sent("message").last))
    }

    private func refused(_ payload: String, topic: String? = nil, to: [String]? = nil) async -> PurpleumeErrorCode? {
        let engine = self.engine!
        return await Outcome { try await engine.sendMessage(payload, topic: topic, to: to) }.error()?.code
    }

    /// Cut signaling and resume it.
    private func resume(_ newOffer: Any?) async throws {
        let index = server.transports.count
        rtc[rtc.count - 1].serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        try await completeJoin(index, resumed: true, data: newOffer)
        let resumes = rtc.count - 1
        await events.wait("reconnected(true)", count: resumes)
    }

    private func assertCallUntouched(line: UInt = #line) async {
        let state = await engine.currentState
        XCTAssertEqual(state, .connected, line: line)
        XCTAssertEqual(rtc.count, 1, line: line)
        for name in ["reconnecting", "disconnected", "rateLimited", "limitExceeded"] { XCTAssertEqual(events.count(name), 0, name, line: line) }
    }

    func testWithoutTheOptionThereIsNoSecondSocket() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        try await completeJoin(0, data: offer())
        _ = try await outcome.value()
        await settle()
        XCTAssertNil(engine.messages)
        XCTAssertEqual(server.transports.count, 1)
        let code = await refused("x")
        XCTAssertEqual(code, .notConnected)
    }

    func testAServerWithoutMessagesOrWithAnOfferWeCannotRead() async throws {
        let offers: [Any?] = [nil, NSNull(), "later", ["ticket": 5], ["ticket": ""]]
        for offer in offers {
            server = FakeServer()
            try await connectWithMessages(offer, grants: ["publish": true, "message": "later"])
            await reach(.unavailable)
            XCTAssertEqual(data.count, 0)
            let code = await refused("x")
            XCTAssertEqual(code, .notConnected)
            await assertCallUntouched()
            await engine.disconnect()
        }
    }

    func testTheURLComesFromTheSignalingURL() throws {
        for (rtc, data) in [
            ("wss://global.rtc.purpleume.com/rtc?v=1", "wss://global.rtc.purpleume.com/data?v=1"),
            ("ws://127.0.0.1:8081/proxy/rtc/?v=1", "ws://127.0.0.1:8081/proxy/data?v=1"),
            // A path that does not end in /rtc is kept as a prefix (docs/data.md section 2, like
            // the Go SDK): a proxy that serves the signaling under a path serves /data under it.
            ("wss://[::1]:8081/other/path#x", "wss://[::1]:8081/other/path/data?v=1"),
            ("wss://proxy.example/purpleume?v=1", "wss://proxy.example/purpleume/data?v=1"),
            ("wss://proxy.example/a/rtc", "wss://proxy.example/a/data?v=1"),
            ("wss://proxy.example/?v=1", "wss://proxy.example/data?v=1"),
        ] {
            XCTAssertEqual(MessageConnection.dataURL(try XCTUnwrap(URL(string: rtc)))?.absoluteString, data)
        }
    }

    func testSendsReceivesAndReportsRefusals() async throws {
        let t = try await open(participants: [ben])
        XCTAssertEqual(t.url?.query, "v=1")
        XCTAssertEqual(t.sent("hello").first?["participantSid"] as? String, "pa_local")
        XCTAssertEqual(t.sent("hello").first?["ticket"] as? String, "ticket-1")

        let (sent, m) = try await sending(t, "hi", topic: "chat", to: ["bob"])
        XCTAssertEqual(m["payload"] as? String, "hi")
        XCTAssertEqual(m["topic"] as? String, "chat")
        XCTAssertEqual(m["to"] as? [String], ["bob"])
        t.push(["type": "ack", "replyTo": m.id, "recipients": 1])
        let result = try await sent.value()
        XCTAssertEqual(result.recipients, 1)

        let refusals: [(String, PurpleumeErrorCode, Int?)] = [("not_found", .notFound, nil), ("rate_limited", .rateLimited, 2000), ("forbidden", .forbidden, 2000)]
        for (wire, code, retryAfterMs) in refusals {
            let (outcome, last) = try await sending(t, "x")
            XCTAssertNil(last["topic"])
            XCTAssertNil(last["to"])
            t.push(["type": "error", "replyTo": last.id, "code": wire, "message": "no", "retryAfter": 2])
            let e = await outcome.error()
            XCTAssertEqual(e?.code, code)
            XCTAssertEqual(e?.retryAfterMs, retryAfterMs)
        }

        let frames = t.sent("message").count
        let bad: [(String, String?, [String]?)] = [
            ("", nil, nil), (String(repeating: "\u{3042}", count: 1366), nil, nil), ("x", "a b", nil), ("x", "", nil),
            ("x", "\u{3042}", nil), ("x", String(repeating: "a", count: 65), nil), ("x", nil, []), ("x", nil, (0..<17).map { "u\($0)" }),
        ]
        for (payload, topic, to) in bad {
            let code = await refused(payload, topic: topic, to: to)
            XCTAssertEqual(code, .invalidRequest)
        }
        XCTAssertEqual(t.sent("message").count, frames)

        t.push(["type": "message", "payload": "\u{65e5}\u{672c}", "topic": "chat", "from": ["sid": "pa_ben", "identity": "user-7"], "sentAt": "2026-12-04T09:00:00.250Z"])
        t.push(["type": "message", "payload": "from the server", "sentAt": "2026-12-04T09:00:01Z"])
        t.pushRaw("{broken")
        t.pushRaw("[1]")
        t.push(["type": "message", "payload": 5])
        t.push(["type": "ack", "replyTo": 999])
        t.push(["type": "message", "payload": "last", "from": "bob", "sentAt": 1])
        await waitUntil("three messages") { self.log.messages.count == 3 }
        let got = log.messages
        XCTAssertEqual(got.map { $0.payload }, ["\u{65e5}\u{672c}", "from the server", "last"])
        XCTAssertEqual(got[0].topic, "chat")
        XCTAssertEqual(got[0].from, MessageSender(sid: "pa_ben", identity: "user-7"))
        XCTAssertEqual(got[0].sentAt.timeIntervalSince1970, 1_796_374_800.25, accuracy: 0.001)
        XCTAssertEqual(got[1].sentAt.timeIntervalSince1970, 1_796_374_801, accuracy: 0.001)
        XCTAssertNil(got[1].from)
        XCTAssertNil(got[1].topic)
        XCTAssertNil(got[2].from)
        await assertCallUntouched()
    }

    func testATokenThatMayOnlyReceive() async throws {
        try await connectWithMessages(offer(), grants: ["publish": true, "subscribe": true, "message": false])
        let t = try await ready(0, canSend: false)
        let permissions = await engine.local?.permissions
        XCTAssertEqual(permissions?.canSendMessages, false)
        let code = await refused("x")
        XCTAssertEqual(code, .forbidden)
        XCTAssertEqual(t.sent("message").count, 0)
    }

    func testComesBackByItselfAndWhatWasOnItsWayFails() async throws {
        let t = try await open()
        let (sent, _) = try await sending(t, "x")
        t.serverClose(1006)
        let lost = await sent.error()
        XCTAssertEqual(lost?.code, .connectionFailed)
        await reach(.connecting)
        let meanwhile = await refused("x")
        XCTAssertEqual(meanwhile, .notConnected)
        let delay = await clock.fireWhenPending(.messagesRetry)
        XCTAssertEqual(delay, 250) // half of 500 ms
        try await ready(1)
        XCTAssertEqual(log.states, [.open, .connecting, .open])
        await assertCallUntouched()
    }

    func testBacksOffUntilAConnectionHasHeld() async throws {
        var t = try await open()
        for (i, held) in [0.0, 0, 0, 10_000].enumerated() {
            clock.advance(ms: held)
            t.serverClose(1006)
            await waitUntil("retry \(i)") { self.clock.requested(.messagesRetry).count == i + 1 }
            await clock.fireWhenPending(.messagesRetry)
            await waitUntil("connection \(i + 1)") { self.data.count == i + 2 }
            t = try await ready(i + 1)
        }
        XCTAssertEqual(clock.requested(.messagesRetry), [250, 500, 1000, 250])
    }

    func testNoAckAndNoAnswer() async throws {
        let t = try await open()
        let (sent, m) = try await sending(t, "x")
        let waited = await clock.fireWhenPending(.messagesAck)
        XCTAssertEqual(waited, 10_000)
        let e = await sent.error()
        XCTAssertEqual(e?.code, .timeout)
        // An ack that comes too late is nobody's business any more.
        t.push(["type": "ack", "replyTo": m.id, "recipients": 1])
        let (next, n) = try await sending(t, "y")
        t.push(["type": "ack", "replyTo": n.id, "recipients": 0])
        let result = try await next.value()
        XCTAssertEqual(result.recipients, 0)
        XCTAssertEqual(log.state, .open)
        await assertCallUntouched()
    }

    func testCloseCodesThatMustNotBeRetriedWaitForTheNextJoined() async throws {
        for code in [4003, 4400, 4401, 4410, 4999] {
            server = FakeServer()
            clock = ManualScheduler()
            let t = try await open()
            t.serverClose(code)
            await reach(.unavailable)
            await settle()
            XCTAssertEqual(clock.requested(.messagesRetry), [], "\(code)")
            XCTAssertEqual(data.count, 1, "\(code)")
            // Signaling is cut and resumed: a new ticket, a new connection.
            try await resume(offer("ticket-2"))
            let next = try await ready(1)
            XCTAssertEqual(next.sent("hello").first?["ticket"] as? String, "ticket-2", "\(code)")
            await engine.disconnect()
        }
    }

    func testAnOpenSocketOutlivesAResumedCallIfItStillAnswers() async throws {
        let t = try await open()
        try await resume(offer("ticket-2"))
        await waitUntil("a ping") { !t.sent("ping").isEmpty }
        XCTAssertEqual(clock.pending(.messagesProbe), [5000])
        t.push(["type": "pong", "replyTo": t.sent("ping")[0].id])
        await waitUntil("the probe to be settled") { self.clock.pending(.messagesProbe).isEmpty }
        XCTAssertEqual(data.count, 1)
        XCTAssertEqual(log.states, [.open])

        // The network changed, and this socket is dead.
        await engine.networkChanged()
        await waitUntil("another ping") { t.sent("ping").count == 2 }
        await clock.fireWhenPending(.messagesProbe)
        await reach(.connecting)
        XCTAssertEqual(t.clientCloseCode, 1000)
        await clock.fireWhenPending(.messagesRetry)
        let next = try await ready(1)
        XCTAssertEqual(next.sent("hello").first?["ticket"] as? String, "ticket-2")
        XCTAssertEqual(rtc.count, 2)
    }

    func testDoesNotConnectWhileTheCallIsAway() async throws {
        let t = try await open()
        rtc[0].serverClose(1006)
        await waitUntil("the call to reconnect") { !self.clock.pending(.reconnectDelay).isEmpty }
        t.serverClose(1006)
        await reach(.connecting)
        await settle()
        XCTAssertEqual(clock.requested(.messagesRetry), [])
        XCTAssertEqual(data.count, 1)
        let index = server.transports.count
        await clock.fireWhenPending(.reconnectDelay)
        try await completeJoin(index, resumed: true, data: offer("ticket-2"))
        try await ready(1)
    }

    func testANewSessionGetsANewConnection() async throws {
        let t = try await open()
        let index = server.transports.count
        rtc[0].serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        try await completeJoin(index, sid: "pa_new", data: offer("ticket-2"))
        await waitUntil("the old one to be closed") { t.clientCloseCode == 1000 }
        let next = try await ready(1)
        XCTAssertEqual(next.sent("hello").first?["participantSid"] as? String, "pa_new")
    }

    func testPingsAndGivesUpOnASilentServer() async throws {
        let t = try await open()
        await clock.fireWhenPending(.messagesPing)
        await waitUntil("a ping") { t.sent("ping").count == 1 }
        // The app was suspended: nothing could be heard, so this is no silence.
        await waitUntil("the next ping to be scheduled") { !self.clock.pending(.messagesPing).isEmpty }
        clock.advance(ms: 600_000)
        await clock.fireWhenPending(.messagesPing)
        await waitUntil("a second ping") { t.sent("ping").count == 2 }
        await clock.fireWhenPending(.messagesPing)
        await waitUntil("a third ping") { t.sent("ping").count == 3 }
        await clock.fireWhenPending(.messagesPing)
        await reach(.connecting)
        XCTAssertEqual(t.clientCloseCode, 1000)
        await assertCallUntouched()
    }

    func testNothingThatHappensHereReachesTheCall() async throws {
        try await connectWithMessages(offer())
        // Never ready.
        for (i, code) in [1011, 4404, 4503, nil].enumerated() {
            await waitUntil("hello \(i)") { self.data.count == i + 1 && !self.data[i].sent("hello").isEmpty }
            if let code = code {
                data[i].serverClose(code)
            } else {
                await clock.fireWhenPending(.messagesHello)
                await waitUntil("it to be given up") { self.data[i].clientCloseCode == 1000 }
            }
            await clock.fireWhenPending(.messagesRetry)
        }
        await waitUntil("a fifth connection") { self.data.count == 5 }
        server.refuse = true
        data[4].serverClose(1006)
        await clock.fireWhenPending(.messagesRetry)
        await waitUntil("a refused connection") { self.data.count == 6 && !self.clock.pending(.messagesRetry).isEmpty }
        XCTAssertEqual(log.states, [])
        await assertCallUntouched()
        await engine.disconnect()
        await reach(.off)
        XCTAssertEqual(clock.pending(.messagesRetry), [])
        XCTAssertEqual(data.count, 6)
    }

    func testASlowConsumerLosesTheOldestMessagesAndNoEvent() async throws {
        try await connectWithMessages(offer(), readMessages: false)
        let t = try await ready(0)
        for i in 0..<300 { t.push(["type": "message", "payload": "\(i)"]) }
        let (sent, m) = try await sending(t, "x")
        t.push(["type": "ack", "replyTo": m.id, "recipients": 1])
        _ = try await sent.value()
        rtc[0].push(["type": "participantJoined", "participant": ben])
        await events.wait("participantJoined(user-7)")
        let connection = try XCTUnwrap(engine.messages)
        await engine.disconnect()
        await reach(.off)
        var got: [String] = []
        for await message in connection.messages { got.append(message.payload) }
        XCTAssertEqual(got, (44..<300).map { "\($0)" })
    }

    func testLeavingClosesItAndThePayloadIsInNoLogLine() async throws {
        let t = try await open()
        let secret = "the-text-nobody-else-sees"
        let (sent, _) = try await sending(t, secret)
        t.push(["type": "message", "payload": secret])
        t.pushRaw("{\"payload\":\"\(secret)")
        await waitUntil("the message") { self.log.messages.count == 1 }
        await engine.disconnect()
        let e = await sent.error()
        XCTAssertEqual(e?.code, .connectionFailed)
        XCTAssertEqual(t.clientCloseCode, 1000)
        await reach(.off)
        let after = await refused("x")
        XCTAssertEqual(after, .notConnected)
        XCTAssertFalse(logs.lines.isEmpty)
        XCTAssertFalse(logs.text.contains(secret))
        XCTAssertFalse(logs.text.contains("ticket-1"))
    }

    // MARK: Sending while the connection is first opened (#234)

    /// Start a send while the connection is being opened and wait until it waits for it.
    private func earlySend(_ payload: String = "early", line: UInt = #line) async -> Outcome<SentMessage> {
        let engine = self.engine!
        let before = clock.requested(.messagesOpenWait).count
        let outcome = Outcome { try await engine.sendMessage(payload) }
        await waitUntil("the send to wait for the connection", line: line) { self.clock.requested(.messagesOpenWait).count > before }
        XCTAssertFalse(outcome.isDone, line: line)
        return outcome
    }

    func testASendRightAfterJoinedWaitsForReadyAndIsSentThen() async throws {
        try await connectWithMessages(offer())
        let early = await earlySend()
        XCTAssertEqual(clock.pending(.messagesOpenWait), [10_000])
        await waitUntil("hello on /data #0") { self.data.count == 1 && !self.data[0].sent("hello").isEmpty }
        XCTAssertEqual(data[0].sent("message").count, 0)
        let t = try await ready(0)
        await waitUntil("the message to be sent") { t.sent("message").count == 1 }
        let m = try XCTUnwrap(t.sent("message").first)
        XCTAssertEqual(m["payload"] as? String, "early")
        t.push(["type": "ack", "replyTo": m.id, "recipients": 2])
        let result = try await early.value()
        XCTAssertEqual(result.recipients, 2)
        await waitUntil("the wait to be cancelled") { self.clock.pending(.messagesOpenWait).isEmpty }
        await assertCallUntouched()
    }

    func testASendThatWaitsGivesUpAfterTenSeconds() async throws {
        try await connectWithMessages(offer())
        let early = await earlySend()
        let waited = await clock.fireWhenPending(.messagesOpenWait)
        XCTAssertEqual(waited, 10_000)
        let e = await early.error()
        XCTAssertEqual(e?.code, .notConnected)
        // When it does open later, the message that gave up is not sent.
        let t = try await ready(0)
        await settle()
        XCTAssertEqual(t.sent("message").count, 0)
        await assertCallUntouched()
    }

    func testASendThatWaitsFailsWhenTheCallEndsOrIsLostMeanwhile() async throws {
        for ends in [true, false] {
            server = FakeServer()
            clock = ManualScheduler()
            try await connectWithMessages(offer())
            let early = await earlySend()
            if ends {
                await engine.disconnect()
            } else {
                rtc[0].serverClose(1006)
            }
            let e = await early.error()
            XCTAssertEqual(e?.code, .notConnected, "ends: \(ends)")
            await waitUntil("the wait to be cancelled") { self.clock.pending(.messagesOpenWait).isEmpty }
            for t in data { XCTAssertEqual(t.sent("message").count, 0, "ends: \(ends)") }
            if !ends {
                // While the call is away, sending fails at once.
                let meanwhile = await refused("x")
                XCTAssertEqual(meanwhile, .notConnected)
                XCTAssertEqual(clock.requested(.messagesOpenWait), [10_000])
            }
            await engine.disconnect()
        }
    }

    func testAfterABreakSendingStillFailsAtOnce() async throws {
        let t = try await open()
        t.serverClose(1006)
        await reach(.connecting)
        let meanwhile = await refused("x")
        XCTAssertEqual(meanwhile, .notConnected)
        XCTAssertEqual(clock.requested(.messagesOpenWait), [])

        // A new session opens a connection for the first time again: a send waits for it.
        let index = server.transports.count
        rtc[0].serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        try await completeJoin(index, sid: "pa_new", data: offer("ticket-2"))
        await waitUntil("a connection for the new session") {
            self.data.contains { $0.sent("hello").first?["participantSid"] as? String == "pa_new" }
        }
        let early = await earlySend()
        let next = try XCTUnwrap(data.last)
        next.push(["type": "ready", "canSend": true, "pingIntervalMs": 25_000])
        await waitUntil("the message to be sent") { next.sent("message").count == 1 }
        let m = try XCTUnwrap(next.sent("message").first)
        next.push(["type": "ack", "replyTo": m.id, "recipients": 0])
        _ = try await early.value()
    }

    func testIsReleasedWithTheEngine() async throws {
        let t = try await open()
        weak var connection = engine.messages
        engine = nil
        await waitUntil("the connection to be released") { connection == nil }
        XCTAssertEqual(t.clientCloseCode, 1000)
    }
}
