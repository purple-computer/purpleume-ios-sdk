import Foundation
import XCTest
@testable import PurpleumeCore

// The room engine against a scripted server and a fake PeerConnection.
// Scenarios ported from sdk/js/test/room.test.ts, plus simulcast and adaptive subscriptions.

/// Counts calls of the token provider.
private final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private let token: String?

    init(_ token: String?) {
        self.token = token
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    var value: String? { token }

    func next() throws -> String {
        lock.lock()
        _calls += 1
        lock.unlock()
        guard let token = token else { throw FakeFailure() }
        return token
    }
}

class EngineTestCase: XCTestCase {
    var server: FakeServer!
    var peers: FakePeerFactory!
    var clock: ManualScheduler!
    var logs: LogCapture!
    var engine: RoomEngine!
    var events: EventLog!
    var token = Fixture.token()

    override func setUp() {
        super.setUp()
        server = FakeServer()
        peers = FakePeerFactory()
        clock = ManualScheduler()
        logs = LogCapture()
        token = Fixture.token()
    }

    override func tearDown() async throws {
        if let engine = engine { await engine.disconnect() }
        clock.cancelAll()
        engine = nil
        try await super.tearDown()
    }

    /// Create the engine (not yet connected).
    func makeEngine(options: EngineOptions = EngineOptions(), logLevel: LogLevel = .silent) throws {
        let server = self.server!
        let peers = self.peers!
        let deps = EngineDependencies(
            makeTransport: { server.makeTransport() },
            makePeer: { peers.make($0) },
            scheduler: clock,
            logger: logs.logger(logLevel))
        engine = try RoomEngine(token: token, options: options, dependencies: deps)
        events = EventLog(engine.events)
    }

    /// Complete a join on connection `index` and return its transport.
    @discardableResult
    func completeJoin(
        _ index: Int,
        sid: String = "pa_local",
        resumed: Bool = false,
        participants: [[String: Any]] = [],
        grants: [String: Any]? = nil,
        resumeToken: String = "rt_0123456789abcdef0123456789abcdef",
        moderation: [String: Any]? = nil,
        maxCameraBitrate: Int = 1_500_000,
        ownTracks: [[String: Any]]? = nil,
        data: Any? = nil,
        maxResolution: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> FakeTransport {
        guard let t = await server.transport(index, file: file, line: line) else { throw TestTimeout() }
        await waitUntil("join on connection #\(index)", file: file, line: line) { !t.sent("join").isEmpty }
        guard let join = t.sent("join").first else { throw TestTimeout() }
        var message = Fixture.joined(
            replyTo: join.id, sid: sid, resumed: resumed, participants: participants,
            resumeToken: resumeToken, maxCameraBitrate: maxCameraBitrate, maxResolution: maxResolution)
        if let grants = grants {
            var p = message["participant"] as? [String: Any] ?? [:]
            p["grants"] = grants
            message["participant"] = p
        }
        if let moderation = moderation { message["moderation"] = moderation }
        if let data = data { message["data"] = data }
        // `joined.participant.tracks`: the state of our own tracks, sent on a resume.
        if let ownTracks = ownTracks {
            var p = message["participant"] as? [String: Any] ?? [:]
            p["tracks"] = ownTracks
            message["participant"] = p
        }
        t.push(message)
        return t
    }

    /// Create the engine, connect and complete the join.
    @discardableResult
    func connect(
        options: EngineOptions = EngineOptions(),
        logLevel: LogLevel = .silent,
        participants: [[String: Any]] = [],
        grants: [String: Any]? = nil,
        moderation: [String: Any]? = nil,
        maxCameraBitrate: Int = 1_500_000,
        maxResolution: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> FakeTransport {
        try makeEngine(options: options, logLevel: logLevel)
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await completeJoin(
            0, participants: participants, grants: grants, moderation: moderation,
            maxCameraBitrate: maxCameraBitrate, maxResolution: maxResolution, file: file, line: line)
        _ = try await outcome.value(file: file, line: line)
        return t
    }

    /// Wait for offer number `index` (0-based) on `t` and return it without answering.
    func offer(_ t: FakeTransport, _ index: Int, file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
        let ok = await waitUntil("offer #\(index)", file: file, line: line) { t.sent("offer").count > index }
        guard ok else { throw TestTimeout() }
        return t.sent("offer")[index]
    }

    /// Answer offer number `index` on `t`: every publication gets `tr_<label>_<mid>` unless rejected.
    @discardableResult
    func answer(
        _ t: FakeTransport,
        _ index: Int,
        label: String = "a",
        rejected: [String: String] = [:],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> [String: Any] {
        let o = try await offer(t, index, file: file, line: line)
        var publications: [[String: Any]] = []
        for mid in o.strings("publications", "mid") where rejected[mid] == nil {
            publications.append(["mid": mid, "trackSid": "tr_\(label)_\(mid)"])
        }
        var message: [String: Any] = [
            "type": "answer",
            "replyTo": o.id,
            "sdp": "v=0\r\no=- 9 9 IN IP4 0.0.0.0\r\na=ice-pwd:serverpassword\r\n",
            "publications": publications,
        ]
        if !rejected.isEmpty {
            message["rejected"] = rejected.keys.sorted().map { ["mid": $0, "code": rejected[$0] ?? ""] }
        }
        t.push(message)
        return o
    }

    func camera(simulcast: Bool = true, owned: Bool = true) -> (FakeLocalMedia, PublishRequest) {
        let media = FakeLocalMedia(.video)
        return (media, PublishRequest(media: media, source: .camera, owned: owned, width: 1280, height: 720, simulcast: simulcast))
    }

    func microphone() -> (FakeLocalMedia, PublishRequest) {
        let media = FakeLocalMedia(.audio)
        return (media, PublishRequest(media: media, source: .microphone, owned: true))
    }

    func publish(_ request: PublishRequest) -> Outcome<(sid: String, cursor: Int)> {
        let engine = self.engine!
        return Outcome { try await engine.publish(request) }
    }

    var peer: FakePeer { peers.peers[peers.peers.count - 1] }

    /// The error of the `disconnected` event, once there is one.
    func disconnectError() -> PurpleumeError? {
        for case .disconnected(_, let error) in events.events { return error }
        return nil
    }

    /// The latest `session` event.
    func lastSession() -> SessionInfo? {
        var last: SessionInfo?
        for case .session(let info) in events.events { last = info }
        return last
    }

    /// The n-th connection (0-based) the engine opened.
    func connection(_ index: Int, file: StaticString = #filePath, line: UInt = #line) async throws -> FakeTransport {
        guard let t = await server.transport(index, file: file, line: line) else { throw TestTimeout() }
        return t
    }

    /// Let work that is already queued on the engine run.
    func settle() async {
        for _ in 0..<5 { _ = await engine.currentState }
    }

    let ben = Fixture.participant("pa_ben", "user-7", tracks: [
        Fixture.track("tr_ben_cam"),
        Fixture.track("tr_ben_mic", kind: "audio", source: "microphone", moderation: "off"),
    ])
}

// MARK: - Connect and join

final class EngineJoinTests: EngineTestCase {
    func testDerivesTheURLFromTheTokenRegionAndSendsTheTokenOnlyInJoin() async throws {
        let t = try await connect(participants: [ben])
        XCTAssertEqual(t.url?.absoluteString, "wss://sjc.rtc.purpleume.com/rtc?v=1")
        let payload = String(token.split(separator: ".")[1])
        XCTAssertFalse(t.url?.absoluteString.contains(payload) ?? true)

        let joins = t.sent("join")
        XCTAssertEqual(joins.count, 1)
        XCTAssertEqual(joins[0]["token"] as? String, token)
        XCTAssertEqual(joins[0].id, 1)
        XCTAssertNil(joins[0]["resume"])
        let client = joins[0]["client"] as? [String: Any]
        XCTAssertEqual(client?["sdk"] as? String, "ios")
        XCTAssertEqual(client?["version"] as? String, purpleumeSDKVersion)
        // The token appears in exactly one frame.
        XCTAssertEqual(t.frames.filter { $0.contains(payload) }.count, 1)
    }

    func testCreatesOnePeerConnectionWithTheUnmodifiedIceServers() async throws {
        try await connect()
        XCTAssertEqual(peers.peers.count, 1)
        XCTAssertEqual(peer.iceServers, [
            WireIceServer(urls: ["stun:turn.sjc.purpleume.com:3478"]),
            WireIceServer(
                urls: ["turn:turn.sjc.purpleume.com:3478?transport=udp"],
                username: "1794787200:pa_local", credential: "turn-credential-secret"),
        ])
    }

    func testAnnouncesTheSessionAndEveryoneAlreadyInTheRoomBeforeConnectReturns() async throws {
        try makeEngine(options: EngineOptions(autoSubscribe: false))
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        try await completeJoin(0, participants: [ben])
        let cursor = try await outcome.value()
        // Everything up to the returned cursor is already emitted: the owner only has to apply it.
        await waitUntil("events up to the cursor") { self.events.events.count >= cursor }
        // The two tracks of one participant keep the order of the JSON array.
        XCTAssertEqual(Array(events.names.prefix(cursor)), [
            "state(connected)",
            "session(pa_local,resumed=false)",
            "participantJoined(user-7)",
            "trackPublished(tr_ben_cam)",
            "trackPublished(tr_ben_mic)",
        ])
        let state = await engine.currentState
        XCTAssertEqual(state, .connected)
        guard case .session(let session)? = events.events.first(where: { if case .session = $0 { return true } else { return false } }) else {
            XCTFail("no session event")
            return
        }
        XCTAssertEqual(session.identity, "user-42")
        XCTAssertEqual(session.roomName, "standup")
        XCTAssertEqual(session.roomSid, "rm_1")
        XCTAssertEqual(session.region, "sjc")
        XCTAssertEqual(session.permissions.sources, [.camera, .microphone, .screen])
        XCTAssertEqual(session.moderation, ModerationStatus(available: true, failMode: .open))
    }

    func testUsesTheRtcUrlOverride() async throws {
        let t = try await connect(options: EngineOptions(rtcUrl: "http://localhost:7880"))
        XCTAssertEqual(t.url?.absoluteString, "ws://localhost:7880/rtc?v=1")
    }

    func testRejectsMalformedTokensWithoutOpeningASocket() {
        token = "not-a-token"
        XCTAssertThrowsError(try makeEngine()) { error in
            XCTAssertEqual((error as? PurpleumeError)?.code, .invalidToken)
        }
        XCTAssertEqual(server.transports.count, 0)
    }

    func testMapsAFatalJoinErrorToThePublicCodeAndDoesNotRetry() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await connection(0)
        await waitUntil("join") { !t.sent("join").isEmpty }
        t.push(["type": "error", "replyTo": t.sent("join")[0].id, "code": "token_expired", "message": "token is past exp", "fatal": true])
        t.serverClose(4401)
        let e = await outcome.error()
        XCTAssertEqual(e?.code, .unauthorized)
        XCTAssertEqual(e?.retryable, false)
        XCTAssertEqual(server.transports.count, 1)
        XCTAssertEqual(peers.peers.count, 0)
        let state = await engine.currentState
        XCTAssertEqual(state, .disconnected)
    }

    func testReportsRateLimitingAtJoinWithRetryAfter() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await connection(0)
        await waitUntil("join") { !t.sent("join").isEmpty }
        t.push(["type": "error", "replyTo": t.sent("join")[0].id, "code": "rate_limited", "message": "slow down", "fatal": true, "retryAfter": 7])
        t.serverClose(4429)
        let e = await outcome.error()
        XCTAssertEqual(e?.code, .rateLimited)
        XCTAssertEqual(e?.retryAfterMs, 7000)
        XCTAssertEqual(e?.retryable, true)
    }

    func testFailsWithConnectionFailedWhenTheServerCannotBeReached() async throws {
        server.refuse = true
        try makeEngine()
        let engine = self.engine!
        let e = await Outcome { try await engine.connect() }.error()
        XCTAssertEqual(e?.code, .connectionFailed)
    }

    func testFailsWithTimeoutWhenTheSocketNeverOpens() async throws {
        server.autoOpen = false
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let ms = await clock.fireWhenPending(.openTimeout)
        XCTAssertEqual(ms, ProtocolTimers.openTimeoutMs)
        let e = await outcome.error()
        XCTAssertEqual(e?.code, .timeout)
    }

    func testFailsWithTimeoutWhenJoinedNeverArrives() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let ms = await clock.fireWhenPending(.requestTimeout)
        XCTAssertEqual(ms, ProtocolTimers.joinTimeoutMs)
        let e = await outcome.error()
        XCTAssertEqual(e?.code, .timeout)
        let t = server.transports[0]
        await waitUntil("the socket to be closed") { t.clientCloseCode != nil }
    }

    func testDisconnectDuringConnectFailsWithAborted() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await connection(0)
        await waitUntil("join") { !t.sent("join").isEmpty }
        await engine.disconnect()
        let e = await outcome.error()
        XCTAssertEqual(e?.code, .aborted)
        // Without `leave` the server holds the session for the resume window and the others see a ghost.
        XCTAssertEqual(t.sent.compactMap { $0["type"] as? String }, ["join", "leave"])
        XCTAssertEqual(t.clientCloseCode, 1000)
    }
}

// MARK: - Publishing

final class EnginePublishTests: EngineTestCase {
    func testPublishesCameraAndMicrophoneWithACompleteDeclarativeOffer() async throws {
        let t = try await connect()
        let (_, micRequest) = microphone()
        let mic = publish(micRequest)
        let first = try await answer(t, 0)
        XCTAssertEqual(first.strings("publications", "mid"), ["0"])
        XCTAssertEqual(first.strings("publications", "source"), ["microphone"])
        XCTAssertEqual(first.entries("subscriptions").count, 0)
        XCTAssertNotNil(first["sdp"] as? String)
        let micResult = try await mic.value()
        XCTAssertEqual(micResult.sid, "tr_a_0")

        let (_, cameraRequest) = camera()
        let cam = publish(cameraRequest)
        // The second offer repeats the microphone: every offer is the complete desired state.
        let second = try await answer(t, 1)
        XCTAssertEqual(second.strings("publications", "mid"), ["0", "1"])
        XCTAssertEqual(second.strings("publications", "source"), ["microphone", "camera"])
        XCTAssertEqual(second.id, (first.id) + 1)
        let camResult = try await cam.value()
        XCTAssertEqual(camResult.sid, "tr_a_1")

        // Sending transceivers only, mapped by mid.
        XCTAssertEqual(peer.transceivers.map { $0.direction }, [.sendOnly, .sendOnly])
        XCTAssertEqual(peer.transceivers.map { $0.createdForSend }, [true, true])
        XCTAssertEqual(peer.offers, [false, false])
        await events.wait("localTrackPublished", count: 2)
        XCTAssertEqual(events.names.filter { $0.hasPrefix("localTrackPublished") }, ["localTrackPublished(tr_a_0)", "localTrackPublished(tr_a_1)"])
    }

    func testThePublishTimeoutSaysWhereThePublishStood() async throws {
        let t = try await connect()
        let (_, micRequest) = microphone()
        let mic = publish(micRequest)
        // The server takes the offer and never answers.
        await waitUntil("the offer") { t.sent("offer").count == 1 }
        _ = await clock.fireWhenPending(.operationTimeout)
        let e = await mic.error()
        XCTAssertEqual(e?.code, .timeout)
        XCTAssertEqual(
            e?.message,
            "publish timed out after 15000 ms (microphone in an offer sent 15.0 s ago; waiting for the answer for 15.0 s)")
    }

    func testCameraIsSimulcastByRequestWithTheFixedRidsAndAnnouncedLayers() async throws {
        let t = try await connect(maxCameraBitrate: 1_200_000)
        let (_, request) = camera(simulcast: true)
        let cam = publish(request)
        let o = try await answer(t, 0)
        let publication = try XCTUnwrap(o.entries("publications").first)
        let layers = try XCTUnwrap(publication["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.compactMap { $0["rid"] as? String }, ["q", "h", "f"])
        XCTAssertEqual(layers.compactMap { $0["width"] as? Int }, [320, 640, 1280])
        XCTAssertEqual(layers.compactMap { $0["height"] as? Int }, [180, 360, 720])
        _ = try await cam.value()

        let encodings = peer.transceivers[0].encodings
        XCTAssertEqual(encodings.map { $0.rid }, ["q", "h", "f"])
        XCTAssertEqual(encodings.map { $0.scaleResolutionDownBy }, [4, 2, 1])
        // The layers add up to exactly the budget, here limits.maxCameraBitrate, split 1:3:11.
        XCTAssertEqual(encodings.map { $0.maxBitrateBps }, [80_000, 240_000, 880_000])

        guard case .localTrackPublished(let info, _)? = events.events.first(where: { if case .localTrackPublished = $0 { return true } else { return false } }) else {
            XCTFail("no localTrackPublished")
            return
        }
        XCTAssertEqual(info.layers.map { $0.rid }, ["q", "h", "f"])
        XCTAssertEqual(info.moderation, .clear)
    }

    func testSimulcastOffAndScreenSharesSendOneEncodingWithoutLayers() async throws {
        let t = try await connect()
        let (_, plain) = camera(simulcast: false)
        let cam = publish(plain)
        let first = try await answer(t, 0)
        XCTAssertNil(first.entries("publications")[0]["layers"])
        _ = try await cam.value()
        XCTAssertEqual(peer.transceivers[0].encodings, [SendEncoding(rid: nil, maxBitrateBps: 1_500_000, scaleResolutionDownBy: nil)])

        // A screen share is never simulcast, even when asked: the server would refuse it.
        let screenMedia = FakeLocalMedia(.video)
        let screen = publish(PublishRequest(media: screenMedia, source: .screen, owned: true, width: 1920, height: 1080, simulcast: true))
        let second = try await answer(t, 1)
        XCTAssertEqual(second.strings("publications", "source"), ["camera", "screen"])
        XCTAssertNil(second.entries("publications")[1]["layers"])
        _ = try await screen.value()
        XCTAssertEqual(peer.transceivers[1].encodings.map { $0.rid }, [nil])
        XCTAssertEqual(peer.transceivers[1].encodings.first?.maxBitrateBps, 1_500_000)
    }

    func testSurfacesRejectedPublicationsAsErrorsAndStopsTheCapturedTrack() async throws {
        let t = try await connect()
        let (media, request) = camera()
        let cam = publish(request)
        try await answer(t, 0, rejected: ["0": "forbidden"])
        let e = await cam.error()
        XCTAssertEqual(e?.code, .forbidden)
        XCTAssertTrue(media.isStopped)
        XCTAssertEqual(peer.transceivers[0].direction, .inactive)
        XCTAssertNil(peer.transceivers[0].track)
        XCTAssertEqual(events.count("localTrackPublished"), 0)

        let (_, micRequest) = microphone()
        let mic = publish(micRequest)
        // The refused section is inactive and not listed again.
        let o = try await offer(t, 1)
        XCTAssertEqual(o.strings("publications", "source"), ["microphone"])
        let micMid = o.strings("publications", "mid")[0]
        t.push(["type": "answer", "replyTo": o.id, "sdp": "v=0", "publications": [], "rejected": [["mid": micMid, "code": "limit_exceeded"]]])
        let limit = await mic.error()
        XCTAssertEqual(limit?.code, .limitExceeded)
        await events.wait("limitExceeded(publish_tracks)")
    }

    func testChecksGrantsStateAndArgumentsBeforeTouchingThePeerConnection() async throws {
        try await connect(grants: ["publish": true, "subscribe": true, "sources": ["microphone"]])
        let (media, request) = camera()
        let e = await publish(request).error()
        XCTAssertEqual(e?.code, .forbidden)
        XCTAssertTrue(media.isStopped, "a captured track must not be left running")
        XCTAssertEqual(peer.transceivers.count, 0)

        let ended = FakeLocalMedia(.audio, ended: true)
        let endedError = await publish(PublishRequest(media: ended, source: .microphone, owned: false)).error()
        XCTAssertEqual(endedError?.code, .invalidRequest)
        XCTAssertFalse(ended.isStopped, "a track the application owns is never stopped")

        let mismatch = await publish(PublishRequest(media: FakeLocalMedia(.video), source: .microphone, owned: false)).error()
        XCTAssertEqual(mismatch?.code, .invalidRequest)
    }

    func testRefusesASecondPublicationOfTheSameSource() async throws {
        let t = try await connect()
        let (_, request) = microphone()
        let mic = publish(request)
        try await answer(t, 0)
        _ = try await mic.value()
        let (_, again) = microphone()
        let e = await publish(again).error()
        XCTAssertEqual(e?.code, .invalidRequest)
    }

    func testUnpublishMakesTheTransceiverInactiveOffersWithoutItAndStopsOwnedMedia() async throws {
        let t = try await connect()
        let (media, request) = camera()
        let cam = publish(request)
        try await answer(t, 0)
        _ = try await cam.value()

        let engine = self.engine!
        let done = Outcome { try await engine.unpublish(.source(.camera)) }
        let o = try await answer(t, 1)
        XCTAssertEqual(o.entries("publications").count, 0)
        _ = try await done.value()
        XCTAssertTrue(media.isStopped)
        XCTAssertEqual(peer.transceivers[0].direction, .inactive)
        XCTAssertNil(peer.transceivers[0].track)
        XCTAssertEqual(events.count("localTrackUnpublished(tr_a_0)"), 1)

        // The idle sending transceiver (same simulcast shape) is reused; its mid gets a new track sid.
        let (_, next) = camera()
        let cam2 = publish(next)
        let third = try await answer(t, 2, label: "b")
        XCTAssertEqual(third.strings("publications", "mid"), ["0"])
        let result = try await cam2.value()
        XCTAssertEqual(result.sid, "tr_b_0")
        XCTAssertEqual(peer.transceivers.count, 1)
        XCTAssertEqual(peer.transceivers[0].direction, .sendOnly)
    }

    func testSwitchingSimulcastOffUsesANewTransceiver() async throws {
        let t = try await connect()
        let (_, simulcast) = camera(simulcast: true)
        let first = publish(simulcast)
        try await answer(t, 0)
        _ = try await first.value()
        let engine = self.engine!
        let done = Outcome { try await engine.unpublish(.source(.camera)) }
        try await answer(t, 1)
        _ = try await done.value()

        let (_, plain) = camera(simulcast: false)
        let second = publish(plain)
        let o = try await answer(t, 2)
        // The simulcast transceiver (mid 0) stays idle; a single-encoding camera gets its own.
        XCTAssertEqual(o.strings("publications", "mid"), ["1"])
        _ = try await second.value()
        XCTAssertEqual(peer.transceivers.count, 2)
        XCTAssertEqual(peer.transceivers[0].direction, .inactive)
    }
}

// MARK: - Negotiation queue

final class EngineNegotiationTests: EngineTestCase {
    func testKeepsOneOfferOutstandingAndCoalescesLaterChangesIntoTheNextOne() async throws {
        let t = try await connect()
        let (_, micRequest) = microphone()
        let mic = publish(micRequest)
        let first = try await offer(t, 0)
        XCTAssertEqual(first.strings("publications", "source"), ["microphone"])

        // Two more changes while the first offer is unanswered.
        let (_, cameraRequest) = camera()
        let cam = publish(cameraRequest)
        let screen = publish(PublishRequest(media: FakeLocalMedia(.video), source: .screen, owned: true, width: 1920, height: 1080))
        await waitUntil("three transceivers") { self.peer.transceivers.count == 3 }
        XCTAssertEqual(t.sent("offer").count, 1, "no second offer while one is outstanding")

        try await answer(t, 0)
        _ = try await mic.value()
        // Exactly one follow-up offer carries both changes, and repeats the microphone.
        let second = try await answer(t, 1)
        XCTAssertEqual(second.strings("publications", "source"), ["microphone", "camera", "screen"])
        _ = try await cam.value()
        _ = try await screen.value()
        XCTAssertEqual(t.sent("offer").count, 2)
        XCTAssertEqual(peer.offers.count, 2)
    }

    func testRollsBackAndFailsTheNewPublicationOnNegotiationFailed() async throws {
        let t = try await connect()
        let (media, request) = camera()
        let cam = publish(request)
        let o = try await offer(t, 0)
        t.push(["type": "error", "replyTo": o.id, "code": "negotiation_failed", "message": "no common codec", "fatal": false])
        let e = await cam.error()
        XCTAssertEqual(e?.code, .connectionFailed)
        XCTAssertEqual(peer.rollbacks, 1)
        XCTAssertFalse(peer.hasLocalOffer)
        XCTAssertTrue(media.isStopped)
        let state = await engine.currentState
        XCTAssertEqual(state, .connected)
    }

    func testFailsThePublicationWhenTheOfferCannotBeCreated() async throws {
        let t = try await connect()
        peer.failCreateOffer = true
        let (_, request) = camera()
        let e = await publish(request).error()
        XCTAssertEqual(e?.code, .connectionFailed)
        XCTAssertEqual(t.sent("offer").count, 0)
    }

    func testAppliesNewIceServersFromNegotiateBeforeOfferingWithAnIceRestart() async throws {
        let t = try await connect()
        let fresh: [[String: Any]] = [["urls": ["turn:turn.sjc.purpleume.com:3478?transport=udp"], "username": "new-user", "credential": "new-credential"]]
        t.push(["type": "negotiate", "iceRestart": true, "iceServers": fresh, "reason": "credentials_refresh"])
        let o = try await answer(t, 0)
        XCTAssertEqual(o.entries("publications").count, 0)
        XCTAssertEqual(peer.iceServers, [WireIceServer(urls: ["turn:turn.sjc.purpleume.com:3478?transport=udp"], username: "new-user", credential: "new-credential")])
        XCTAssertEqual(peer.offers, [true])
        // New servers first, then the offer.
        XCTAssertEqual(Array(peer.callLog.prefix(2)), ["setIceServers", "createOffer(iceRestart)"])

        // Without iceServers and with iceRestart false: a plain offer, configuration untouched.
        t.push(["type": "negotiate", "iceRestart": false])
        try await answer(t, 1)
        await waitUntil("second offer") { self.peer.offers.count == 2 }
        XCTAssertEqual(peer.offers, [true, false])
        XCTAssertEqual(peer.callLog.filter { $0 == "setIceServers" }.count, 1)
    }

    func testCollapsesSeveralNegotiateRequestsIntoOneOffer() async throws {
        let t = try await connect()
        t.push(["type": "negotiate", "iceRestart": false])
        _ = try await offer(t, 0)
        t.push(["type": "negotiate", "iceRestart": false])
        t.push(["type": "negotiate", "iceRestart": true])
        t.push(["type": "negotiate", "iceRestart": false])
        // The frames were handled while offer 0 is still unanswered.
        t.push(["type": "moderationStatus", "available": false, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(t.sent("offer").count, 1)
        try await answer(t, 0)
        try await answer(t, 1)
        await waitUntil("two offers") { self.peer.offers.count == 2 }
        XCTAssertEqual(peer.offers, [false, true])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus", count: 2)
        XCTAssertEqual(t.sent("offer").count, 2)
    }

    func testTricklesLocalCandidatesAndQueuesRemoteOnesUntilTheAnswerIsApplied() async throws {
        let t = try await connect()
        let local = WireCandidate(candidate: "candidate:1 1 udp 1 192.0.2.1 5000 typ host", sdpMid: "0", sdpMLineIndex: 0)
        peer.emit(.localCandidate(local))
        await waitUntil("candidate message") { !t.sent("candidate").isEmpty }
        let sent = t.sent("candidate")[0]["candidate"] as? [String: Any]
        XCTAssertEqual(sent?["candidate"] as? String, local.candidate)
        XCTAssertEqual(sent?["sdpMid"] as? String, "0")
        XCTAssertEqual(sent?["sdpMLineIndex"] as? Int, 0)

        // A remote candidate that overtakes the answer waits for it.
        let (_, request) = microphone()
        let mic = publish(request)
        let o = try await offer(t, 0)
        t.push(["type": "candidate", "candidate": ["candidate": "candidate:9 1 udp 1 198.51.100.10 40012 typ host", "sdpMid": "0", "sdpMLineIndex": 0]])
        t.push(["type": "moderationStatus", "available": false, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(peer.addedCandidates.count, 0)
        t.push(["type": "answer", "replyTo": o.id, "sdp": "v=0", "publications": [["mid": "0", "trackSid": "tr_a_0"]]])
        _ = try await mic.value()
        await waitUntil("queued candidate applied") { self.peer.addedCandidates.count == 1 }
        XCTAssertEqual(peer.addedCandidates[0].sdpMid, "0")
    }

    func testRestartsIceByItselfWhenIceFails() async throws {
        let t = try await connect()
        peer.emit(.iceState(.failed))
        try await answer(t, 0)
        await waitUntil("ICE restart offer") { self.peer.offers == [true] }
        await events.wait("connectionQuality(lost)")

        // `disconnected` gets a grace period first: ICE often recovers by itself.
        peer.emit(.iceState(.disconnected))
        let ms = await clock.fireWhenPending(.iceGrace)
        XCTAssertEqual(ms, 3000)
        try await answer(t, 1)
        await waitUntil("second ICE restart") { self.peer.offers == [true, true] }
    }

    func testNetworkChangeRestartsIceAndProbesTheSocket() async throws {
        let t = try await connect()
        clock.advance(ms: 5000)
        await engine.networkChanged()
        // New candidates are needed on the new path.
        try await answer(t, 0)
        await waitUntil("ICE restart offer") { self.peer.offers == [true] }
        XCTAssertEqual(t.sent("ping").count, 1)
        // The answer arrived after the probe was sent: the socket is alive, so it is kept.
        let ms = await clock.fireWhenPending(.networkProbe)
        XCTAssertEqual(ms, 3000)
        await settle()
        XCTAssertEqual(events.count("reconnecting"), 0)
        let state = await engine.currentState
        XCTAssertEqual(state, .connected)
    }

    func testNetworkChangeDropsASocketThatStaysSilent() async throws {
        let t = try await connect()
        clock.advance(ms: 5000)
        await engine.networkChanged()
        _ = try await offer(t, 0)
        // Nothing at all arrives on the old path: resume on the new one without waiting for
        // the keepalive to notice.
        await clock.fireWhenPending(.networkProbe)
        await events.wait("reconnecting")
        XCTAssertNotNil(t.clientCloseCode)
    }
}

// MARK: - Subscribing

final class EngineSubscribeTests: EngineTestCase {
    func testAutoSubscribesToTracksPresentAtJoinAndPublishedLater() async throws {
        let t = try await connect(participants: [ben])
        let o = try await answer(t, 0)
        let subs = o.entries("subscriptions")
        XCTAssertEqual(Set(subs.compactMap { $0["trackSid"] as? String }), ["tr_ben_cam", "tr_ben_mic"])
        // Video subscriptions state their quality in every offer; audio ones carry none.
        for s in subs {
            if s["trackSid"] as? String == "tr_ben_cam" {
                XCTAssertEqual(s["quality"] as? String, "auto")
            } else {
                XCTAssertNil(s["quality"])
            }
        }
        await events.wait("trackSubscribed", count: 2)
        // Receive-only transceivers, mapped by mid.
        XCTAssertEqual(peer.transceivers.map { $0.direction }, [.recvOnly, .recvOnly])
        XCTAssertEqual(peer.transceivers.map { $0.createdForSend }, [false, false])
        for s in subs {
            let mid = try XCTUnwrap(s["mid"] as? String)
            let expected: TrackKind = (s["trackSid"] as? String) == "tr_ben_cam" ? .video : .audio
            XCTAssertEqual(peer.transceiver(mid: mid)?.kind, expected)
        }

        t.push(["type": "participantJoined", "participant": Fixture.participant("pa_cy", "user-9")])
        t.push(["type": "trackPublished", "participantSid": "pa_cy", "track": Fixture.track("tr_cy_cam")])
        let second = try await answer(t, 1)
        XCTAssertEqual(second.entries("subscriptions").count, 3)
        await events.wait("trackSubscribed(tr_cy_cam)")
        XCTAssertEqual(events.count("participantJoined(user-9)"), 1)
    }

    func testDoesNotSubscribeWithAutoSubscribeOffUntilAsked() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(t.sent("offer").count, 0)
        XCTAssertEqual(peer.transceivers.count, 0)

        let engine = self.engine!
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        let o = try await answer(t, 0)
        XCTAssertEqual(o.strings("subscriptions", "trackSid"), ["tr_ben_cam"])
        _ = try await sub.value()
        XCTAssertEqual(events.count("trackSubscribed(tr_ben_cam)"), 1)
        // Subscribing again resolves at once, without another offer.
        _ = try await Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }.value()
        XCTAssertEqual(t.sent("offer").count, 1)
    }

    func testUnsubscribeIsInactivePlusOmissionAndTheMidIsOnlyReusedForReceiving() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        let engine = self.engine!
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        try await answer(t, 0)
        _ = try await sub.value()
        XCTAssertEqual(peer.transceivers.count, 1)

        let unsub = Outcome { try await engine.unsubscribe(trackSid: "tr_ben_cam") }
        let o = try await answer(t, 1)
        XCTAssertEqual(o.entries("subscriptions").count, 0)
        _ = try await unsub.value()
        // Inactive, never stopped; the transceiver is kept.
        XCTAssertEqual(peer.transceivers[0].direction, .inactive)
        XCTAssertEqual(events.count("trackUnsubscribed(tr_ben_cam)"), 1)

        // Publishing a camera now must not reuse the mid that received.
        let (_, request) = camera()
        let cam = publish(request)
        let third = try await answer(t, 2)
        XCTAssertEqual(third.strings("publications", "mid"), ["1"])
        _ = try await cam.value()
        XCTAssertEqual(peer.transceivers.count, 2)
        XCTAssertEqual(peer.transceivers[0].direction, .inactive)
        XCTAssertTrue(peer.transceivers[1].createdForSend)

        // Subscribing again reuses the idle receiving mid.
        let again = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        let fourth = try await answer(t, 3)
        XCTAssertEqual(fourth.strings("subscriptions", "mid"), ["0"])
        _ = try await again.value()
        XCTAssertEqual(peer.transceivers.count, 2)
        XCTAssertEqual(peer.transceivers[0].direction, .recvOnly)
    }

    func testFreesTheSubscriptionWhenTheTrackIsUnpublishedOrTheParticipantLeaves() async throws {
        let t = try await connect(participants: [ben])
        try await answer(t, 0)
        await events.wait("trackSubscribed", count: 2)

        t.push(["type": "trackUnpublished", "participantSid": "pa_ben", "trackSid": "tr_ben_cam"])
        let o = try await answer(t, 1)
        XCTAssertEqual(o.strings("subscriptions", "trackSid"), ["tr_ben_mic"])
        await events.wait("trackUnpublished(tr_ben_cam)")
        XCTAssertEqual(events.count("trackUnsubscribed(tr_ben_cam)"), 1)

        t.push(["type": "participantLeft", "participantSid": "pa_ben", "reason": "left"])
        let last = try await answer(t, 2)
        XCTAssertEqual(last.entries("subscriptions").count, 0)
        await events.wait("participantLeft(user-7,left)")
        XCTAssertEqual(events.count("trackUnpublished(tr_ben_mic)"), 1)
        XCTAssertTrue(peer.transceivers.allSatisfy { $0.direction == .inactive })
    }

    func testSurfacesRejectedSubscriptionsAsErrors() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        let engine = self.engine!
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        try await answer(t, 0, rejected: ["0": "not_found"])
        let e = await sub.error()
        XCTAssertEqual(e?.code, .notConnected)
        XCTAssertEqual(peer.transceivers[0].direction, .inactive)
        XCTAssertEqual(events.count("trackSubscribed"), 0)
    }

    func testRefusesToSubscribeWithoutTheGrantOrForAnUnknownTrack() async throws {
        let t = try await connect(participants: [ben], grants: ["publish": true, "subscribe": false, "sources": ["camera"]])
        let engine = self.engine!
        let e = await Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }.error()
        XCTAssertEqual(e?.code, .forbidden)
        let gone = await Outcome { try await engine.subscribe(trackSid: "tr_nope") }.error()
        XCTAssertEqual(gone?.code, .notConnected)
        XCTAssertEqual(t.sent("offer").count, 0)
    }

    func testQualityChangesWithoutRenegotiationAndIsRepeatedInLaterOffers() async throws {
        let t = try await connect(participants: [ben])
        let first = try await answer(t, 0)
        await events.wait("trackSubscribed", count: 2)
        let camMid = try XCTUnwrap(first.entries("subscriptions").first { $0["trackSid"] as? String == "tr_ben_cam" }?["mid"] as? String)

        await engine.setQuality(trackSid: "tr_ben_cam", quality: .low)
        await waitUntil("subscriptionQuality") { !t.sent("subscriptionQuality").isEmpty }
        let message = t.sent("subscriptionQuality")[0]
        XCTAssertEqual(message["mid"] as? String, camMid)
        XCTAssertEqual(message["quality"] as? String, "low")
        XCTAssertEqual(t.sent("offer").count, 1, "no SDP exchange for a quality change")

        // A `not_found` reply (the subscription ended meanwhile) is ignored.
        t.push(["type": "error", "replyTo": message.id, "code": "not_found", "message": "no subscription", "fatal": false])

        // The next offer states the quality again: omitting it would reset it to auto.
        t.push(["type": "negotiate", "iceRestart": false])
        let second = try await answer(t, 1)
        let cam = try XCTUnwrap(second.entries("subscriptions").first { $0["trackSid"] as? String == "tr_ben_cam" })
        XCTAssertEqual(cam["quality"] as? String, "low")
        let state = await engine.currentState
        XCTAssertEqual(state, .connected)
    }

    func testQualitySetBeforeSubscribingTravelsInTheBindingOffer() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        let engine = self.engine!
        await engine.setQuality(trackSid: "tr_ben_cam", quality: .medium)
        XCTAssertEqual(t.sent("subscriptionQuality").count, 0)
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        let o = try await answer(t, 0)
        XCTAssertEqual(o.entries("subscriptions")[0]["quality"] as? String, "medium")
        _ = try await sub.value()
    }

    func testSubscriptionOrderIsTheBandwidthPriority() async throws {
        let cy = Fixture.participant("pa_cy", "user-9", tracks: [Fixture.track("tr_cy_cam")])
        let dee = Fixture.participant("pa_dee", "user-10", tracks: [Fixture.track("tr_dee_cam")])
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [cy, dee])
        let engine = self.engine!
        let a = Outcome { try await engine.subscribe(trackSid: "tr_cy_cam") }
        try await answer(t, 0)
        _ = try await a.value()
        let b = Outcome { try await engine.subscribe(trackSid: "tr_dee_cam") }
        let second = try await answer(t, 1)
        _ = try await b.value()
        // Equal priorities: the order of subscribing.
        XCTAssertEqual(second.strings("subscriptions", "trackSid"), ["tr_cy_cam", "tr_dee_cam"])

        // A higher number comes first. The order travels in a new offer: there is no message for it.
        await engine.setPriority(trackSid: "tr_dee_cam", priority: 10)
        let third = try await answer(t, 2)
        XCTAssertEqual(third.strings("subscriptions", "trackSid"), ["tr_dee_cam", "tr_cy_cam"])
        // Setting the same value again, or a value that does not change the order, sends nothing.
        await engine.setPriority(trackSid: "tr_dee_cam", priority: 10)
        await engine.setPriority(trackSid: "tr_cy_cam", priority: 5)
        await engine.setPriority(trackSid: "tr_nope", priority: 99)
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(t.sent("offer").count, 3)
        XCTAssertEqual(events.count("subscriptionState(tr_dee_cam,true,auto,10)"), 1)
    }

    func testNeverSendsSubscriptionQualityBeforeTheSubscriptionIsAnswered() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        let engine = self.engine!
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        let pending = try await offer(t, 0)
        // The offer is out and unanswered: the server has not bound the mid yet.
        await engine.setQuality(trackSid: "tr_ben_cam", quality: .low)
        XCTAssertEqual(pending.entries("subscriptions")[0]["quality"] as? String, "auto")
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(t.sent("subscriptionQuality").count, 0, "the mid is not bound yet")
        try await answer(t, 0)
        _ = try await sub.value()
        // Once the answer has bound the mid, the server is told (the offer said `auto`).
        await waitUntil("subscriptionQuality after the answer") { t.sent("subscriptionQuality").count == 1 }
        XCTAssertEqual(t.sent("subscriptionQuality")[0]["quality"] as? String, "low")
        XCTAssertEqual(t.sent("subscriptionQuality")[0]["mid"] as? String, pending.strings("subscriptions", "mid")[0])
        // And every later offer repeats the value.
        t.push(["type": "negotiate", "iceRestart": false])
        let next = try await answer(t, 1)
        XCTAssertEqual(next.entries("subscriptions")[0]["quality"] as? String, "low")
        XCTAssertEqual(t.sent("subscriptionQuality").count, 1)
    }

    func testReportsPausedAndResumedSubscriptions() async throws {
        let t = try await connect(participants: [ben])
        let first = try await answer(t, 0)
        await events.wait("trackSubscribed", count: 2)
        let camMid = try XCTUnwrap(first.entries("subscriptions").first { $0["trackSid"] as? String == "tr_ben_cam" }?["mid"] as? String)

        // An unknown reason is treated as bandwidth.
        t.push(["type": "subscriptionPaused", "mid": camMid, "trackSid": "tr_ben_cam", "reason": "something_new"])
        await events.wait("trackPaused(tr_ben_cam,bandwidth)")
        // A repeat does not announce it twice.
        t.push(["type": "subscriptionPaused", "mid": camMid, "trackSid": "tr_ben_cam", "reason": "bandwidth"])
        t.push(["type": "subscriptionResumed", "mid": camMid, "trackSid": "tr_ben_cam"])
        await events.wait("trackResumed(tr_ben_cam,bandwidth)")
        XCTAssertEqual(events.count("trackPaused"), 1)
        // A mid that is bound to another track, or to nothing, is ignored.
        t.push(["type": "subscriptionPaused", "mid": camMid, "trackSid": "tr_other", "reason": "bandwidth"])
        t.push(["type": "subscriptionPaused", "mid": "99", "trackSid": "tr_ben_cam", "reason": "bandwidth"])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(events.count("trackPaused"), 1)
        XCTAssertEqual(t.sent("offer").count, 1, "pausing needs no renegotiation")
    }
}

// MARK: - Mute and moderation

final class EngineMuteModerationTests: EngineTestCase {
    private func publishCamera(_ t: FakeTransport) async throws -> FakeLocalMedia {
        let (media, request) = camera()
        let cam = publish(request)
        try await answer(t, 0)
        _ = try await cam.value()
        return media
    }

    func testMutesLocallyAndTellsTheServer() async throws {
        let t = try await connect()
        let media = try await publishCamera(t)
        try await engine.setMuted(.source(.camera), muted: true)
        XCTAssertFalse(media.isEnabled)
        await waitUntil("mute message") { !t.sent("mute").isEmpty }
        let mute = t.sent("mute")[0]
        XCTAssertEqual(mute["trackSid"] as? String, "tr_a_0")
        XCTAssertEqual(mute["muted"] as? Bool, true)
        await events.wait("trackMuted(local,tr_a_0,true)")
        // No SDP exchange is involved.
        XCTAssertEqual(t.sent("offer").count, 1)
        // Muting again is a no-op.
        try await engine.setMuted(.sid("tr_a_0"), muted: true)
        XCTAssertEqual(t.sent("mute").count, 1)

        try await engine.setMuted(.sid("tr_a_0"), muted: false)
        XCTAssertTrue(media.isEnabled)
        await events.wait("trackMuted(local,tr_a_0,false)")
        XCTAssertEqual(t.sent("mute").count, 2)
    }

    private func serverMute(_ t: FakeTransport, _ sid: String, _ muted: Bool) {
        t.push(["type": "trackMuted", "participantSid": "pa_local", "trackSid": sid, "muted": muted, "by": "server"])
    }

    private func expectForbidden(_ target: PublicationTarget, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await engine.setMuted(target, muted: false)
            XCTFail("an unmute of a track the server muted must throw", file: file, line: line)
        } catch let e as PurpleumeError {
            XCTAssertEqual(e.code, .forbidden, file: file, line: line)
            XCTAssertFalse(e.retryable, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    func testFollowsAServerMuteAndRefusesAnUnmuteLocallyBeforeAnyMediaLeaves() async throws {
        let t = try await connect()
        let media = try await publishCamera(t)
        // The server muted us through the REST API: the publisher is told too.
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=false")
        XCTAssertFalse(media.isEnabled)

        // Only the server lifts it: refused here, before anything changes.
        await expectForbidden(.source(.camera))
        await expectForbidden(.sid("tr_a_0"))
        XCTAssertFalse(media.isEnabled)
        XCTAssertTrue(t.sent("mute").isEmpty)
        XCTAssertEqual(events.count("trackMuted(local"), 1)
        let state = await engine.currentState
        XCTAssertEqual(state, .connected)

        // Lifted, and the user had not muted: the camera sends again.
        serverMute(t, "tr_a_0", false)
        await events.wait("trackMuted(local,tr_a_0,false) server=false publisher=false")
        XCTAssertTrue(media.isEnabled)
        XCTAssertEqual(events.count("trackMuted(local"), 2)
    }

    func testKeepsTheUserMutedWhenTheServerLiftsItsMuteIfTheUserMutedMeanwhile() async throws {
        let t = try await connect()
        let media = try await publishCamera(t)
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=false")

        // Muting is the user's to say even while the server mutes the track: the server takes
        // it as the publisher's. Same `muted`, but who holds it changed.
        try await engine.setMuted(.source(.camera), muted: true)
        XCTAssertEqual(t.sent("mute").count, 1)
        XCTAssertEqual(t.sent("mute")[0]["muted"] as? Bool, true)
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=true")

        // The server lifts its mute; the publisher's still stands, so it states `muted: true`.
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=false publisher=true")
        XCTAssertFalse(media.isEnabled)
        XCTAssertEqual(t.sent("mute").count, 1)

        // A second server mute is a mute again, not a lift.
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=true", count: 2)
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=false publisher=true", count: 2)

        // Only the user unmutes it.
        try await engine.setMuted(.source(.camera), muted: false)
        XCTAssertEqual(t.sent("mute").last?["muted"] as? Bool, false)
        XCTAssertTrue(media.isEnabled)
        await events.wait("trackMuted(local,tr_a_0,false) server=false publisher=false")
    }

    func testKeepsTheUserMutedWhenTheLiftCrossesTheUserMuteOnTheWay() async throws {
        let t = try await connect()
        let media = try await publishCamera(t)
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=false")
        try await engine.setMuted(.source(.camera), muted: true)
        // The server lifted its mute before it read our `mute`: it states `muted: false`.
        serverMute(t, "tr_a_0", false)
        await events.wait("trackMuted(local,tr_a_0,true) server=false publisher=true")
        XCTAssertFalse(media.isEnabled)
        XCTAssertEqual(events.count("trackMuted(local,tr_a_0,false)"), 0)
    }

    func testTakesTheMuteBackWhenTheServerMutesTheTrackWhileAnUnmuteIsOnItsWay() async throws {
        let t = try await connect()
        let media = try await publishCamera(t)
        try await engine.setMuted(.source(.camera), muted: true)
        try await engine.setMuted(.source(.camera), muted: false)
        XCTAssertEqual(t.sent("mute").count, 2)
        // The REST mute came first; the unmute is then refused.
        serverMute(t, "tr_a_0", true)
        t.push(["type": "error", "replyTo": t.sent("mute")[1].id, "code": "forbidden", "message": "track was muted by the server", "fatal": false])
        // The server still holds the publisher's mute: so does the SDK.
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=true")
        XCTAssertFalse(media.isEnabled)

        // So the lift says `muted: true`, and the track stays muted until the user unmutes it.
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=false publisher=true")
        XCTAssertFalse(media.isEnabled)
        XCTAssertEqual(t.sent("mute").count, 2)
    }

    func testAppliesAServerMuteOfANewPublicationThatArrivesBeforeItsAnswer() async throws {
        let t = try await connect()
        let (media, request) = microphone()
        let mic = publish(request)
        let o = try await offer(t, 0)
        let mid = try XCTUnwrap(o.strings("publications", "mid").first)
        let sid = "tr_a_\(mid)"
        // The server tells the publisher of a muted source right after the answer; the SDK may
        // still be applying the answer then. One for somebody else's unknown track is not kept.
        serverMute(t, sid, true)
        t.push(["type": "trackMuted", "participantSid": "pa_other", "trackSid": "tr_nope", "muted": true, "by": "server"])
        try await answer(t, 0)
        _ = try await mic.value()
        var info: PublicationInfo?
        for case .localTrackPublished(let i, _) in events.events where i.sid == sid { info = i }
        let published = try XCTUnwrap(info)
        XCTAssertTrue(published.muted)
        XCTAssertTrue(published.mutedByServer)
        XCTAssertFalse(published.mutedByPublisher)
        XCTAssertFalse(media.isEnabled)
        // Known before the publication was announced: no event of its own, and not a lift of
        // anything: it is the first word on this track.
        XCTAssertEqual(events.count("trackMuted"), 0)
        XCTAssertTrue(t.sent("mute").isEmpty)
        // So the next one is the lift.
        serverMute(t, sid, false)
        await events.wait("trackMuted(local,\(sid),false) server=false publisher=false")
        XCTAssertTrue(media.isEnabled)
    }

    func testLiftingOurOwnMuteLeavesAServerMuteAloneAndSaysTheUnmuteOnceTheServerLiftsIts() async throws {
        // The camera muted on the way into the background, then muted by the server while the
        // app was away. Coming back must not ask the server to unmute it (it would refuse).
        let t = try await connect()
        let media = try await publishCamera(t)
        try await engine.setMuted(.source(.camera), muted: true)
        await waitUntil("mute message") { t.sent("mute").count == 1 }
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=true")
        let lifted = try await engine.liftOwnMute(.source(.camera))
        XCTAssertFalse(lifted)
        XCTAssertEqual(t.sent("mute").count, 1, "no unmute is sent")
        XCTAssertFalse(media.isEnabled)
        await events.wait("trackMuted(local,tr_a_0,true) server=true publisher=false")

        // The server lifts its mute but still holds the publisher's (`muted: true`): the SDK says
        // the unmute, and the camera sends again.
        serverMute(t, "tr_a_0", true)
        await events.wait("trackMuted(local,tr_a_0,false) server=false publisher=false")
        await waitUntil("unmute message") { t.sent("mute").count == 2 }
        XCTAssertEqual(t.sent("mute")[1]["muted"] as? Bool, false)
        XCTAssertTrue(media.isEnabled)
    }

    func testLiftingOurOwnMuteUnmutesWhenTheServerDidNotMute() async throws {
        let t = try await connect()
        let media = try await publishCamera(t)
        try await engine.setMuted(.source(.camera), muted: true)
        await waitUntil("mute message") { t.sent("mute").count == 1 }
        let lifted = try await engine.liftOwnMute(.source(.camera))
        XCTAssertTrue(lifted)
        await waitUntil("unmute message") { t.sent("mute").count == 2 }
        XCTAssertEqual(t.sent("mute")[1]["muted"] as? Bool, false)
        XCTAssertTrue(media.isEnabled)
        await events.wait("trackMuted(local,tr_a_0,false)")
    }

    func testTakesOffForATrackThatIsNoLongerModerated() async throws {
        let t = try await connect(
            options: EngineOptions(autoSubscribe: false), participants: [ben],
            moderation: ["enabled": true, "available": true, "failMode": "closed", "processedIn": "sjc"])
        // A remote track not analysed under fail mode closed, then no longer moderated.
        t.push(["type": "trackModerationStatus", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "moderation": "unavailable", "reason": "project_concurrency", "failMode": "closed"])
        t.push(["type": "trackModerationStatus", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "moderation": "off", "reason": "ignored", "failMode": "open"])
        await events.wait("trackModerationStatus(user-7,tr_ben_cam,off,-,open)")

        // Our own camera, flagged and cleared, then no longer moderated.
        let (_, request) = camera()
        let cam = publish(request)
        let o = try await offer(t, 0)
        let mid = try XCTUnwrap(o.strings("publications", "mid").first)
        let sid = "tr_a_\(mid)"
        try await answer(t, 0)
        _ = try await cam.value()
        t.push(["type": "moderation", "trackSid": sid, "participantSid": "pa_local", "state": "flagged", "category": "sexual", "action": "blur", "incidentId": "inc_1"])
        t.push(["type": "moderation", "trackSid": sid, "participantSid": "pa_local", "state": "clear", "category": "sexual", "action": "blur"])
        t.push(["type": "trackModerationStatus", "trackSid": sid, "participantSid": "pa_local", "moderation": "off", "failMode": "open"])
        await events.wait("trackModerationStatus(local,\(sid),off,-,open)")
        // An outage leaves an `off` track off, and the recovery does not bring it back.
        let recoveries = events.count("moderationStatus(true,closed,sjc)")
        t.push(["type": "moderationStatus", "available": false, "failMode": "closed"])
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed", "processedIn": "sjc"])
        await events.wait("moderationStatus(true,closed,sjc)", count: recoveries + 1)
        XCTAssertEqual(events.count("publicationModeration(\(sid)"), 0)
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam"), 0)
        // No blur and no placeholder for an `off` track.
        XCTAssertEqual(
            ModerationCover.of(state: .off, action: .blur, trackFailMode: .closed, roomFailMode: .closed),
            ModerationCover(blurred: false, placeholder: false))
    }

    func testKeepsAnOffThatOvertakesTheAnswer() async throws {
        let t = try await connect(moderation: ["enabled": true, "available": true, "failMode": "open", "processedIn": "sjc"])
        let (_, request) = camera()
        let cam = publish(request)
        let o = try await offer(t, 0)
        let mid = try XCTUnwrap(o.strings("publications", "mid").first)
        let sid = "tr_a_\(mid)"
        t.push(["type": "trackModerationStatus", "trackSid": sid, "participantSid": "pa_local", "moderation": "off", "failMode": "open"])
        try await answer(t, 0)
        _ = try await cam.value()
        await events.wait("trackModerationStatus(local,\(sid),off,-,open)")
    }

    func testReportsRemoteMuteChanges() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        t.push(["type": "trackMuted", "participantSid": "pa_ben", "trackSid": "tr_ben_cam", "muted": true, "by": "publisher"])
        await events.wait("trackMuted(user-7,tr_ben_cam,true)")
        t.push(["type": "trackMuted", "participantSid": "pa_ben", "trackSid": "tr_ben_cam", "muted": true, "by": "publisher"])
        t.push(["type": "trackMuted", "participantSid": "pa_ben", "trackSid": "tr_ben_cam", "muted": false, "by": "publisher"])
        await events.wait("trackMuted(user-7,tr_ben_cam,false)")
        XCTAssertEqual(events.count("trackMuted"), 2)
    }

    func testTheModerationIncidentIdReachesTheEvent() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "flagged", "category": "sexual", "action": "blur", "incidentId": "inc_01JCM4TE0G3K6P9R2V5X8Z1A4D"])
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "clear", "category": "sexual", "action": "blur"])
        await events.wait("moderation", count: 2)
        let ids: [String?] = events.events.compactMap {
            if case .moderation(_, _, _, _, _, let incidentId, _, _) = $0 { return .some(incidentId) }
            return nil
        }
        XCTAssertEqual(ids, ["inc_01JCM4TE0G3K6P9R2V5X8Z1A4D", nil])
    }

    func testReportsModerationForRemoteTracksAndForTheLocalPreview() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        _ = try await publishCamera(t)

        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "flagged", "category": "sexual", "action": "blur", "incidentId": "inc_1"])
        await events.wait("moderation(user-7,tr_ben_cam,flagged,sexual,blur)")
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "clear", "category": "sexual", "action": "blur"])
        await events.wait("moderation(user-7,tr_ben_cam,clear,sexual,blur)")

        // `moderation` goes to everyone including the publisher: the local track is flagged too.
        t.push(["type": "moderation", "trackSid": "tr_a_0", "participantSid": "pa_local", "state": "flagged", "category": "violence", "action": "blur"])
        await events.wait("moderation(local,tr_a_0,flagged,violence,blur)")

        // An unknown action is treated as notify; an unknown category is passed through.
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "flagged", "category": "new_category", "action": "shadowban"])
        await events.wait("moderation(user-7,tr_ben_cam,flagged,new_category,notify)")
        // An unknown state or track is ignored.
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "weird", "category": "sexual", "action": "blur"])
        t.push(["type": "moderation", "trackSid": "tr_nope", "participantSid": "pa_ben", "state": "flagged", "category": "sexual", "action": "blur"])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(events.count("moderation("), 4)
    }

    func testALateJoinerLearnsTheModerationStateFromJoinedAndTrackPublished() async throws {
        let flagged = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam", moderation: "flagged", action: "blur")])
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [flagged])
        func published(_ sid: String) -> PublicationInfo? {
            for e in events.events {
                if case .trackPublished(_, let info) = e, info.sid == sid { return info }
            }
            return nil
        }
        XCTAssertEqual(published("tr_ben_cam")?.moderation, .flagged)
        XCTAssertEqual(published("tr_ben_cam")?.moderationAction, .blur)

        t.push(["type": "trackPublished", "participantSid": "pa_ben", "track": Fixture.track("tr_ben_screen", source: "screen", moderation: "flagged", action: "block")])
        await events.wait("trackPublished(tr_ben_screen)")
        XCTAssertEqual(published("tr_ben_screen")?.moderationAction, .block)
    }

    func testTracksModerationAvailability() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        _ = try await publishCamera(t)
        t.push(["type": "moderationStatus", "available": false, "failMode": "closed"])
        await events.wait("moderationStatus(false,closed,-)")
        // Clear video tracks become `unavailable`; audio (off) is untouched.
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam,unavailable)"), 1)
        XCTAssertEqual(events.count("publicationModeration(tr_a_0,unavailable)"), 1)
        XCTAssertEqual(events.count("publicationModeration(tr_ben_mic"), 0)
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed"])
        await events.wait("moderationStatus(true,closed,-)")
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam,clear)"), 1)
        XCTAssertEqual(events.count("publicationModeration(tr_a_0,clear)"), 1)
    }
}

extension EngineMuteModerationTests {
    func testTellsTheApplicationWhenRequestedModerationIsNotApplied() async throws {
        try await connect(moderation: ["enabled": false, "available": true, "failMode": "open", "unmoderatedReason": "region_none"])
        guard case .session(let session)? = events.events.first(where: { if case .session = $0 { return true } else { return false } }) else {
            XCTFail("no session event")
            return
        }
        XCTAssertFalse(session.videoModerationEnabled)
        XCTAssertEqual(session.unmoderatedReason, "region_none")
        XCTAssertNil(session.moderation.processedIn)
    }

    func testExposesWhereFramesAreAnalysedAndAppliesTheAvailabilityRuleOnAFailOver() async throws {
        let t = try await connect(
            options: EngineOptions(autoSubscribe: false), participants: [ben],
            moderation: ["enabled": true, "available": true, "failMode": "closed", "processedIn": "sjc"])
        guard case .session(let session)? = events.events.first(where: { if case .session = $0 { return true } else { return false } }) else {
            XCTFail("no session event")
            return
        }
        XCTAssertTrue(session.videoModerationEnabled)
        XCTAssertNil(session.unmoderatedReason)
        XCTAssertEqual(session.moderation, ModerationStatus(available: true, failMode: .closed, processedIn: "sjc"))

        // One track is not analysed for a reason of its own.
        t.push(["type": "trackModerationStatus", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "moderation": "unavailable", "reason": "project_concurrency", "failMode": "closed"])
        await events.wait("trackModerationStatus(user-7,tr_ben_cam,unavailable,project_concurrency,closed)")

        // The place of analysis moves while the service stays available. Nothing was
        // interrupted, but the client rule of section 4.8 has no exception: `available: true`
        // makes every unavailable track clear, whatever made it unavailable, and the server
        // names again, right after it, each track that is still not analysed.
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed", "processedIn": "ams"])
        t.push(["type": "trackModerationStatus", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "moderation": "unavailable", "reason": "project_concurrency", "failMode": "closed"])
        await events.wait("moderationStatus(true,closed,ams)")
        await events.wait("trackModerationStatus(user-7,tr_ben_cam,unavailable,project_concurrency,closed)", count: 2)
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam,clear)"), 1)

        // An outage: the track is unavailable already and stays so. The recovery covers it.
        t.push(["type": "moderationStatus", "available": false, "failMode": "closed"])
        await events.wait("moderationStatus(false,closed,-)")
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam,unavailable)"), 0)
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed", "processedIn": "ams"])
        await events.wait("moderationStatus(true,closed,ams)", count: 2)
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam,clear)"), 2)

        // Every status states `processedIn` anew. Without the member (or with an empty one)
        // frames are analysed nowhere: the last known region is replaced, not kept.
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed"])
        await events.wait("moderationStatus(true,closed,-)")
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed", "processedIn": "sjc"])
        await events.wait("moderationStatus(true,closed,sjc)")
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed", "processedIn": ""])
        await events.wait("moderationStatus(true,closed,-)", count: 2)
    }

    func testKeepsATrackModerationStatusThatOvertakesTheAnswerAndAppliesItThen() async throws {
        let t = try await connect()
        let (_, request) = camera()
        let cam = publish(request)
        let o = try await offer(t, 0)
        let mid = try XCTUnwrap(o.strings("publications", "mid").first)
        let sid = "tr_a_\(mid)"
        // The server knows the track sid before the client does: the message is about a track
        // of our own that the answer has not named yet.
        t.push(["type": "trackModerationStatus", "trackSid": sid, "participantSid": "pa_local", "moderation": "unavailable", "reason": "node_concurrency", "failMode": "closed"])
        // An unknown track of somebody else is not kept.
        t.push(["type": "trackModerationStatus", "trackSid": "tr_nope", "participantSid": "pa_other", "moderation": "unavailable", "failMode": "closed"])
        try await answer(t, 0)
        _ = try await cam.value()
        await events.wait("trackModerationStatus(local,\(sid),unavailable,node_concurrency,closed)")
        // Applied after the publication was announced: the owner knows the track by then.
        let names = events.names
        let published = try XCTUnwrap(names.firstIndex(of: "localTrackPublished(\(sid))"))
        let status = try XCTUnwrap(names.firstIndex { $0.hasPrefix("trackModerationStatus(local") })
        XCTAssertLessThan(published, status)
        XCTAssertEqual(events.count("trackModerationStatus"), 1)
    }

    func testReportsTrackModerationStatusForRemoteAndLocalTracksWithUnknownReasons() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        let (_, request) = camera()
        let cam = publish(request)
        try await answer(t, 0)
        _ = try await cam.value()

        t.push(["type": "trackModerationStatus", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "moderation": "unavailable", "reason": "a_reason_from_the_future", "failMode": "open"])
        await events.wait("trackModerationStatus(user-7,tr_ben_cam,unavailable,a_reason_from_the_future,open)")
        t.push(["type": "trackModerationStatus", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "moderation": "clear", "failMode": "open"])
        await events.wait("trackModerationStatus(user-7,tr_ben_cam,clear,-,open)")
        // The publisher is told about its own track too.
        t.push(["type": "trackModerationStatus", "trackSid": "tr_a_0", "participantSid": "pa_local", "moderation": "unavailable", "reason": "unsupported_codec", "failMode": "closed"])
        await events.wait("trackModerationStatus(local,tr_a_0,unavailable,unsupported_codec,closed)")
        // An unknown state or track is ignored.
        t.push(["type": "trackModerationStatus", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "moderation": "sideways", "failMode": "open"])
        t.push(["type": "trackModerationStatus", "trackSid": "tr_nope", "participantSid": "pa_ben", "moderation": "clear", "failMode": "open"])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(events.count("trackModerationStatus"), 3)
    }

    func testARefusedJoinCarriesTheServersReason() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await connection(0)
        await waitUntil("join") { !t.sent("join").isEmpty }
        t.push([
            "type": "error", "replyTo": t.sent("join")[0].id, "code": "forbidden",
            "reason": "moderation_unavailable_in_region", "message": "moderation is required", "fatal": true,
        ])
        t.serverClose(4403)
        let e = await outcome.error()
        XCTAssertEqual(e?.code, .forbidden)
        XCTAssertEqual(e?.reason, "moderation_unavailable_in_region")
        XCTAssertEqual(server.transports.count, 1)
    }
}

// MARK: - Paused moderation

extension EngineMuteModerationTests {
    private static let resumesAt = "2027-01-07T00:00:00Z"

    private func moderationEvents() -> [(sid: String, state: ModerationState, reason: String?, resumesAt: Date?)] {
        events.events.compactMap {
            if case .moderation(_, let sid, let state, _, _, _, let reason, let resumesAt) = $0 { return (sid, state, reason, resumesAt) }
            return nil
        }
    }

    private func publishedInfo(_ sid: String) -> PublicationInfo? {
        for e in events.events {
            if case .trackPublished(_, let info) = e, info.sid == sid { return info }
        }
        return nil
    }

    func testAPauseAndAResumeReachTheEventAndThePublication() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        _ = try await publishCamera(t)

        // A remote track: paused for the quota, with the date it resumes.
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "paused", "reason": "quota", "resumesAt": Self.resumesAt])
        await events.wait("moderation(user-7,tr_ben_cam,paused,quota,\(Self.resumesAt))")
        let paused = try XCTUnwrap(moderationEvents().last)
        XCTAssertEqual(paused.resumesAt, ISO8601DateFormatter().date(from: Self.resumesAt))
        // Our own camera: paused for a review, without a date.
        t.push(["type": "moderation", "trackSid": "tr_a_0", "participantSid": "pa_local", "state": "paused", "reason": "review"])
        await events.wait("moderation(local,tr_a_0,paused,review,-)")
        // An unknown reason is passed through as it is.
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "paused", "reason": "a_reason_from_the_future"])
        await events.wait("moderation(user-7,tr_ben_cam,paused,a_reason_from_the_future,-)")

        // `moderationStatus` does not change a paused track, either way.
        t.push(["type": "moderationStatus", "available": false, "failMode": "closed"])
        t.push(["type": "moderationStatus", "available": true, "failMode": "closed"])
        await events.wait("moderationStatus(true,closed,-)")
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam"), 0)
        XCTAssertEqual(events.count("publicationModeration(tr_a_0"), 0)
        // No blur and no placeholder for a paused track (with fail mode closed the server holds it back).
        XCTAssertEqual(
            ModerationCover.of(state: .paused, action: .block, trackFailMode: .closed, roomFailMode: .closed),
            ModerationCover(blurred: false, placeholder: false))

        // Resumed: the track is clear again, so the next outage makes it unavailable.
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "resumed"])
        await events.wait("moderation(user-7,tr_ben_cam,resumed,-,-)")
        t.push(["type": "moderationStatus", "available": false, "failMode": "open"])
        await events.wait("moderationStatus(false,open,-)")
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam,unavailable)"), 1)
        XCTAssertEqual(events.count("publicationModeration(tr_a_0"), 0, "our own camera is still paused")
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus(true,open,-)")

        // A `trackModerationStatus` replaces a pause.
        t.push(["type": "trackModerationStatus", "trackSid": "tr_a_0", "participantSid": "pa_local", "moderation": "unavailable", "reason": "node_concurrency", "failMode": "closed"])
        await events.wait("trackModerationStatus(local,tr_a_0,unavailable,node_concurrency,closed)")

        // Flagged and clear behave as before and carry no reason.
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "flagged", "category": "sexual", "action": "blur"])
        await events.wait("moderation(user-7,tr_ben_cam,flagged,sexual,blur)")
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "clear", "category": "sexual", "action": "blur"])
        await events.wait("moderation(user-7,tr_ben_cam,clear,sexual,blur)")
        let last = try XCTUnwrap(moderationEvents().last)
        XCTAssertNil(last.reason)
        XCTAssertNil(last.resumesAt)

        // A state this SDK does not know is still ignored.
        let before = events.count("moderation(")
        t.push(["type": "moderation", "trackSid": "tr_ben_cam", "participantSid": "pa_ben", "state": "suspended", "reason": "quota"])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open", "processedIn": "sjc"])
        await events.wait("moderationStatus(true,open,sjc)")
        XCTAssertEqual(events.count("moderation("), before)
    }

    func testALateJoinerSeesAPausedTrackInJoinedAndTrackPublishedWithoutAnEvent() async throws {
        let paused = Fixture.participant("pa_ben", "user-7", tracks: [
            Fixture.track("tr_ben_cam", moderation: "paused", pause: ["reason": "quota", "resumesAt": Self.resumesAt]),
            Fixture.track("tr_ben_mic", kind: "audio", source: "microphone", moderation: "off"),
        ])
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [paused])
        XCTAssertEqual(publishedInfo("tr_ben_cam")?.moderation, .paused)
        XCTAssertEqual(
            publishedInfo("tr_ben_cam")?.moderationPause,
            ModerationPause(reason: "quota", resumesAt: ISO8601DateFormatter().date(from: Self.resumesAt)))

        t.push(["type": "trackPublished", "participantSid": "pa_ben", "track": Fixture.track("tr_ben_screen", source: "screen", moderation: "paused", pause: ["reason": "review"])])
        await events.wait("trackPublished(tr_ben_screen)")
        XCTAssertEqual(publishedInfo("tr_ben_screen")?.moderationPause, ModerationPause(reason: "review"))
        // A malformed `moderationPause` does not cost the track.
        var odd = Fixture.track("tr_ben_odd", source: "screen", moderation: "paused")
        odd["moderationPause"] = "quota"
        t.push(["type": "trackPublished", "participantSid": "pa_ben", "track": odd])
        await events.wait("trackPublished(tr_ben_odd)")
        XCTAssertEqual(publishedInfo("tr_ben_odd")?.moderation, .paused)
        XCTAssertEqual(publishedInfo("tr_ben_odd")?.moderationPause, ModerationPause(reason: ""))
        // A track that is not paused has no pause.
        XCTAssertEqual(publishedInfo("tr_ben_mic")?.moderation, .off)
        XCTAssertNil(publishedInfo("tr_ben_mic")?.moderationPause)
        XCTAssertEqual(events.count("moderation("), 0)

        t.push(["type": "moderationStatus", "available": false, "failMode": "closed"])
        await events.wait("moderationStatus(false,closed,-)")
        XCTAssertEqual(events.count("publicationModeration("), 0)
    }

    func testKeepsAPauseThatOvertakesTheAnswer() async throws {
        let t = try await connect()
        let (_, request) = camera()
        let cam = publish(request)
        let o = try await offer(t, 0)
        let mid = try XCTUnwrap(o.strings("publications", "mid").first)
        let sid = "tr_a_\(mid)"
        t.push(["type": "moderation", "trackSid": sid, "participantSid": "pa_local", "state": "paused", "reason": "quota", "resumesAt": Self.resumesAt])
        // A pause of an unknown track of somebody else is not kept.
        t.push(["type": "moderation", "trackSid": "tr_nope", "participantSid": "pa_other", "state": "paused", "reason": "quota"])
        try await answer(t, 0)
        _ = try await cam.value()
        await events.wait("moderation(local,\(sid),paused,quota,\(Self.resumesAt))")
        let names = events.names
        let published = try XCTUnwrap(names.firstIndex(of: "localTrackPublished(\(sid))"))
        let pause = try XCTUnwrap(names.firstIndex { $0.hasPrefix("moderation(local") })
        XCTAssertLessThan(published, pause)
        XCTAssertEqual(events.count("moderation("), 1)
    }

    func testResumeTakesAPauseFromJoined() async throws {
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        let t = try await connect(participants: [onlyCam])
        try await answer(t, 0)
        await events.wait("trackSubscribed(tr_ben_cam)")
        let (_, camRequest) = camera()
        let cam = publish(camRequest)
        try await answer(t, 1)
        let camSid = try await cam.value().sid

        // The pause began during the gap.
        let pausedBen = Fixture.participant("pa_ben", "user-7", tracks: [
            Fixture.track("tr_ben_cam", moderation: "paused", pause: ["reason": "quota", "resumesAt": Self.resumesAt]),
        ])
        let own: [String: Any] = [
            "sid": camSid, "kind": "video", "source": "camera", "muted": false, "moderation": "paused",
            "moderationPause": ["reason": "quota", "resumesAt": Self.resumesAt],
        ]
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        _ = try await connection(1)
        try await completeJoin(1, resumed: true, participants: [pausedBen], ownTracks: [own])
        await events.wait("reconnected(true)")
        XCTAssertEqual(events.count("publicationModeration(\(camSid),paused,quota)"), 1)
        XCTAssertEqual(events.count("publicationModeration(tr_ben_cam,paused,quota)"), 1)
    }
}

// MARK: - Reconnection

final class EngineReconnectTests: EngineTestCase {
    /// Connected, with a camera published and Ben's camera subscribed.
    private func established(options: EngineOptions = EngineOptions()) async throws -> FakeTransport {
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        let t = try await connect(options: options, participants: [onlyCam])
        try await answer(t, 0)
        await events.wait("trackSubscribed(tr_ben_cam)")
        let (_, request) = camera()
        let cam = publish(request)
        try await answer(t, 1)
        _ = try await cam.value()
        return t
    }

    func testResumesAfterASocketDropSameSessionIceRestartCompleteState() async throws {
        let t = try await established()
        let before = peer
        clock.setRandom(0.5)
        t.serverClose(1006)
        await events.wait("reconnecting(1,150)")
        await clock.fireWhenPending(.reconnectDelay)

        let t2 = try await connection(1)
        await waitUntil("resuming join") { !t2.sent("join").isEmpty }
        let join = t2.sent("join")[0]
        let resume = try XCTUnwrap(join["resume"] as? [String: Any])
        XCTAssertEqual(resume["participantSid"] as? String, "pa_local")
        XCTAssertEqual(resume["resumeToken"] as? String, "rt_0123456789abcdef0123456789abcdef")
        XCTAssertEqual(join["token"] as? String, token)

        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        try await completeJoin(1, resumed: true, participants: [onlyCam], resumeToken: "rt_second0123456789abcdef")
        // The existing PeerConnection is kept; the offer restarts ICE and repeats everything.
        let o = try await answer(t2, 0)
        XCTAssertEqual(o.strings("publications", "source"), ["camera"])
        XCTAssertEqual(o.strings("subscriptions", "trackSid"), ["tr_ben_cam"])
        await events.wait("reconnected(true)")
        XCTAssertEqual(peers.peers.count, 1)
        XCTAssertTrue(peer === before)
        XCTAssertFalse(before.isClosed)
        XCTAssertEqual(peer.offers.last, true)
        XCTAssertTrue(peer.callLog.contains("setIceServers"))
        // Sids are unchanged: nothing was unpublished or republished.
        XCTAssertEqual(events.count("localTrackPublished"), 1)
        XCTAssertEqual(events.count("localTrackUnpublished"), 0)
        XCTAssertEqual(events.count("trackSubscribed"), 1)
        XCTAssertEqual(events.count("session(pa_local,resumed=true)"), 1)

        // The next drop uses the latest resume token.
        t2.serverClose(1011)
        await clock.fireWhenPending(.reconnectDelay)
        let t3 = try await connection(2)
        await waitUntil("second resuming join") { !t3.sent("join").isEmpty }
        XCTAssertEqual((t3.sent("join")[0]["resume"] as? [String: Any])?["resumeToken"] as? String, "rt_second0123456789abcdef")
    }

    func testResumeReconcilesWhatChangedDuringTheGap() async throws {
        let t = try await established()
        let camMid = try XCTUnwrap(t.sent("offer")[0].strings("subscriptions", "mid").first)
        t.push(["type": "subscriptionPaused", "mid": camMid, "trackSid": "tr_ben_cam", "reason": "bandwidth"])
        await events.wait("trackPaused")
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)

        // During the gap Ben muted his camera, Cy joined, and the pause ended.
        let ben2 = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam", muted: true)])
        let cy = Fixture.participant("pa_cy", "user-9", tracks: [Fixture.track("tr_cy_cam")])
        try await completeJoin(1, resumed: true, participants: [ben2, cy])
        await events.wait("reconnected(true)")
        XCTAssertEqual(events.count("trackMuted(user-7,tr_ben_cam,true)"), 1)
        XCTAssertEqual(events.count("participantJoined(user-9)"), 1)
        // Whether the pause ended is not known yet: the server names what is paused now right
        // after `joined`, and its silence only counts once the ICE-restart offer is answered.
        XCTAssertEqual(events.count("trackResumed"), 0)
        let o = try await answer(t2, 0)
        XCTAssertEqual(Set(o.strings("subscriptions", "trackSid")), ["tr_ben_cam", "tr_cy_cam"])
        // Not named again by then: it has resumed (no `subscriptionResumed` is sent for it).
        await events.wait("trackResumed(tr_ben_cam,bandwidth)")
        XCTAssertEqual(events.count("trackPaused"), 1)
        XCTAssertEqual(events.count("trackResumed"), 1)
    }

    func testASubscriptionStillPausedAfterAResumeIsConfirmedNotAnnouncedAgain() async throws {
        let t = try await established()
        let camMid = try XCTUnwrap(t.sent("offer")[0].strings("subscriptions", "mid").first)
        t.push(["type": "subscriptionPaused", "mid": camMid, "trackSid": "tr_ben_cam", "reason": "bandwidth"])
        await events.wait("trackPaused")
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        try await completeJoin(1, resumed: true, participants: [onlyCam])
        // The server repeats it right after `joined`, before it has seen the ICE-restart offer.
        t2.push(["type": "subscriptionPaused", "mid": camMid, "trackSid": "tr_ben_cam", "reason": "bandwidth"])
        await events.wait("reconnected(true)")
        try await answer(t2, 0)
        t2.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        // A confirmation, not news: the application saw one pause and no resume.
        XCTAssertEqual(events.count("trackPaused"), 1)
        XCTAssertEqual(events.count("trackResumed"), 0)
        // It is still paused, so the resume that follows later is news.
        t2.push(["type": "subscriptionResumed", "mid": camMid, "trackSid": "tr_ben_cam"])
        await events.wait("trackResumed(tr_ben_cam,bandwidth)")
        XCTAssertEqual(events.count("trackResumed"), 1)
    }

    func testResumeAppliesWhatHappenedToOurOwnTracksDuringTheGap() async throws {
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        let t = try await connect(participants: [onlyCam])
        try await answer(t, 0)
        await events.wait("trackSubscribed(tr_ben_cam)")
        let (camMedia, camRequest) = camera()
        let cam = publish(camRequest)
        try await answer(t, 1)
        let camSid = try await cam.value().sid
        let (micMedia, micRequest) = microphone()
        let mic = publish(micRequest)
        try await answer(t, 2)
        let micSid = try await mic.value().sid

        // During the first gap the server muted the microphone (REST) and the camera stopped
        // being analysed. `joined.participants` does not list us; `joined.participant.tracks` does.
        let muted: [String: Any] = ["sid": micSid, "kind": "audio", "source": "microphone", "muted": true, "moderation": "off", "mutedBy": "server"]
        let unjudged: [String: Any] = [
            "sid": camSid, "kind": "video", "source": "camera", "muted": false, "moderation": "unavailable",
            "moderationReason": "project_concurrency", "moderationFailMode": "closed",
        ]
        // A publication the server holds and this client never heard of is ignored.
        let unknown: [String: Any] = ["sid": "tr_unknown", "kind": "video", "source": "screen", "muted": true, "moderation": "clear", "mutedBy": "server"]
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        try await completeJoin(1, resumed: true, participants: [onlyCam], ownTracks: [muted, unjudged, unknown])
        await events.wait("reconnected(true)")
        XCTAssertEqual(events.count("trackMuted(local,\(micSid),true)"), 1)
        XCTAssertFalse(micMedia.isEnabled)
        XCTAssertTrue(camMedia.isEnabled)
        XCTAssertEqual(events.count("publicationModeration(\(camSid),unavailable)"), 1)
        XCTAssertEqual(events.count("trackModerationStatus(local,\(camSid),unavailable,project_concurrency,closed)"), 1)
        try await answer(t2, 0)
        XCTAssertTrue(t2.sent("mute").isEmpty, "a server mute is not answered with a mute of our own")

        // A second gap during which nothing changed: nothing is announced twice.
        t2.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t3 = try await connection(2)
        try await completeJoin(2, resumed: true, participants: [onlyCam], ownTracks: [muted, unjudged])
        await events.wait("reconnected(true)", count: 2)
        XCTAssertEqual(events.count("trackMuted(local"), 1)
        XCTAssertEqual(events.count("trackModerationStatus(local"), 1)
        XCTAssertEqual(events.count("publicationModeration(\(camSid)"), 1)
        try await answer(t3, 0)

        // A third gap: the server lifted its mute, and the camera was flagged with `block`.
        t3.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t4 = try await connection(3)
        try await completeJoin(3, resumed: true, participants: [onlyCam], ownTracks: [
            ["sid": micSid, "kind": "audio", "source": "microphone", "muted": false, "moderation": "off"],
            ["sid": camSid, "kind": "video", "source": "camera", "muted": false, "moderation": "flagged", "moderationAction": "block"],
        ])
        await events.wait("reconnected(true)", count: 3)
        XCTAssertEqual(events.count("trackMuted(local,\(micSid),false)"), 1)
        XCTAssertTrue(micMedia.isEnabled)
        var flaggedWithBlock = false
        for e in events.events {
            if case .publicationModeration(let identity, let sid, let state, let action, _) = e,
               identity == nil, sid == camSid, state == .flagged, action == .block {
                flaggedWithBlock = true
            }
        }
        XCTAssertTrue(flaggedWithBlock, "the flag raised during the gap is taken from joined.participant.tracks")
        // The per-track status is over: no second trackModerationStatus was raised for it.
        XCTAssertEqual(events.count("trackModerationStatus(local"), 1)
        try await answer(t4, 0)
        XCTAssertTrue(t4.sent("mute").isEmpty)

        // A fourth gap: not analysed again. A fifth: analysed again, which is reported like the
        // `trackModerationStatus {clear}` that was missed.
        t4.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t5 = try await connection(4)
        try await completeJoin(4, resumed: true, participants: [onlyCam], ownTracks: [unjudged])
        await events.wait("reconnected(true)", count: 4)
        XCTAssertEqual(events.count("trackModerationStatus(local,\(camSid),unavailable,project_concurrency,closed)"), 2)
        try await answer(t5, 0)
        t5.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t6 = try await connection(5)
        try await completeJoin(5, resumed: true, participants: [onlyCam], ownTracks: [
            ["sid": camSid, "kind": "video", "source": "camera", "muted": false, "moderation": "clear"],
        ])
        await events.wait("reconnected(true)", count: 5)
        XCTAssertEqual(events.count("trackModerationStatus(local,\(camSid),clear,-,open)"), 1)
        try await answer(t6, 0)
    }

    func testAResumeNeverUndoesTheUsersOwnMute() async throws {
        let t = try await established()
        try await engine.setMuted(.source(.camera), muted: true)
        await waitUntil("mute message") { t.sent("mute").count == 1 }
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        // That `mute` was lost with the socket: the server lists the camera as not muted.
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        try await completeJoin(1, resumed: true, participants: [onlyCam], ownTracks: [
            ["sid": "tr_a_1", "kind": "video", "source": "camera", "muted": false, "moderation": "clear"],
        ])
        await events.wait("reconnected(true)")
        // What the user chose stands; the server is told again.
        await waitUntil("mute repeated") { t2.sent("mute").count == 1 }
        XCTAssertEqual(t2.sent("mute")[0]["trackSid"] as? String, "tr_a_1")
        XCTAssertEqual(t2.sent("mute")[0]["muted"] as? Bool, true)
        XCTAssertEqual(events.count("trackMuted(local,tr_a_1"), 1)
    }

    /// Connected with Ben's camera subscribed and our camera published as `tr_a_1`.
    private func establishedWithCamera() async throws -> (FakeTransport, FakeLocalMedia) {
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        let t = try await connect(participants: [onlyCam])
        try await answer(t, 0)
        await events.wait("trackSubscribed(tr_ben_cam)")
        let (media, request) = camera()
        let cam = publish(request)
        try await answer(t, 1)
        _ = try await cam.value()
        return (t, media)
    }

    private func pushServerMute(_ t: FakeTransport, _ participantSid: String, _ sid: String, _ muted: Bool) {
        t.push(["type": "trackMuted", "participantSid": participantSid, "trackSid": sid, "muted": muted, "by": "server"])
    }

    func testAFreshRejoinDoesNotTurnAServerMuteIntoAMuteOfTheUser() async throws {
        let (t, camMedia) = try await establishedWithCamera()
        let (micMedia, micRequest) = microphone()
        let mic = publish(micRequest)
        try await answer(t, 2)
        let micSid = try await mic.value().sid
        // The server muted both; the user muted the camera too.
        pushServerMute(t, "pa_local", "tr_a_1", true)
        pushServerMute(t, "pa_local", micSid, true)
        await events.wait("trackMuted(local,\(micSid),true) server=true publisher=false")
        try await engine.setMuted(.source(.camera), muted: true)
        await events.wait("trackMuted(local,tr_a_1,true) server=true publisher=true")

        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let ben2 = Fixture.participant("pa_ben2", "user-7", tracks: [Fixture.track("tr_ben_cam2")])
        try await completeJoin(1, sid: "pa_local2", resumed: false, participants: [ben2])
        let t2 = try await connection(1)
        try await answer(t2, 0, label: "b")
        await events.wait("reconnected(false)")
        await events.wait("localTrackPublished(tr_b_", count: 2)
        var fresh: [TrackSource: PublicationInfo] = [:]
        for case .localTrackPublished(let info, _) in events.events where info.sid.hasPrefix("tr_b_") { fresh[info.source] = info }
        let cam2 = try XCTUnwrap(fresh[.camera])
        let mic2 = try XCTUnwrap(fresh[.microphone])
        // The new session holds no server mute: only the user's own is sent again.
        await waitUntil("mute of the camera") { t2.sent("mute").count == 1 }
        XCTAssertEqual(t2.sent("mute").count, 1)
        XCTAssertEqual(t2.sent("mute")[0]["trackSid"] as? String, cam2.sid)
        XCTAssertEqual(t2.sent("mute")[0]["muted"] as? Bool, true)
        XCTAssertTrue(cam2.muted)
        XCTAssertTrue(cam2.mutedByPublisher)
        XCTAssertFalse(cam2.mutedByServer)
        XCTAssertFalse(camMedia.isEnabled)
        XCTAssertFalse(mic2.muted)
        XCTAssertFalse(mic2.mutedByServer)
        XCTAssertTrue(micMedia.isEnabled)

        // A server that carries the mute over tells the new publication: it is the server's again.
        pushServerMute(t2, "pa_local2", mic2.sid, true)
        await events.wait("trackMuted(local,\(mic2.sid),true) server=true publisher=false")
        XCTAssertFalse(micMedia.isEnabled)
    }

    func testAResumeKeepsAServerMuteApartFromAMuteOfTheUserThatTheServerAlsoHolds() async throws {
        let (t, media) = try await establishedWithCamera()
        pushServerMute(t, "pa_local", "tr_a_1", true)
        await events.wait("trackMuted(local,tr_a_1,true) server=true publisher=false")
        // The user muted too while the server muted the track.
        try await engine.setMuted(.source(.camera), muted: true)
        await events.wait("trackMuted(local,tr_a_1,true) server=true publisher=true")

        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        // The server lifted its own mute during the gap; the publisher's is still in force there.
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        try await completeJoin(1, resumed: true, participants: [onlyCam], ownTracks: [
            ["sid": "tr_a_1", "kind": "video", "source": "camera", "muted": true, "moderation": "off", "mutedBy": "publisher"],
        ])
        await events.wait("reconnected(true)")
        await events.wait("trackMuted(local,tr_a_1,true) server=false publisher=true")
        XCTAssertFalse(media.isEnabled)
        XCTAssertTrue(t2.sent("mute").isEmpty)
        XCTAssertEqual(events.count("trackMuted(local,tr_a_1,false)"), 0)
        try await answer(t2, 0)
    }

    func testAResumeSaysTheMuteOfTheUserAgainWhenTheServerStillMutesTheTrack() async throws {
        let (t, media) = try await establishedWithCamera()
        pushServerMute(t, "pa_local", "tr_a_1", true)
        await events.wait("trackMuted(local,tr_a_1,true) server=true publisher=false")
        try await engine.setMuted(.source(.camera), muted: true)
        await events.wait("trackMuted(local,tr_a_1,true) server=true publisher=true")

        // That `mute` may have been lost with the socket; the server still mutes the track.
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        try await completeJoin(1, resumed: true, participants: [onlyCam], ownTracks: [
            ["sid": "tr_a_1", "kind": "video", "source": "camera", "muted": true, "moderation": "off", "mutedBy": "server"],
        ])
        await events.wait("reconnected(true)")
        // The server takes the publisher's mute while it mutes the track: so the lift leaves it muted.
        await waitUntil("mute repeated") { t2.sent("mute").count == 1 }
        XCTAssertEqual(t2.sent("mute")[0]["trackSid"] as? String, "tr_a_1")
        XCTAssertEqual(t2.sent("mute")[0]["muted"] as? Bool, true)
        XCTAssertEqual(events.count("trackMuted(local,tr_a_1"), 2, "nothing changed for the application")
        try await answer(t2, 0)
        pushServerMute(t2, "pa_local", "tr_a_1", true)
        await events.wait("trackMuted(local,tr_a_1,true) server=false publisher=true")
        XCTAssertFalse(media.isEnabled)
    }

    func testAbandonsTheOfferInFlightWhenTheSocketDropsAndRollsItBack() async throws {
        let t = try await established()
        let (_, request) = microphone()
        let mic = publish(request)
        _ = try await offer(t, 2)
        XCTAssertTrue(peer.hasLocalOffer)
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let onlyCam = Fixture.participant("pa_ben", "user-7", tracks: [Fixture.track("tr_ben_cam")])
        try await completeJoin(1, resumed: true, participants: [onlyCam])
        let t2 = server.transports[1]
        let o = try await answer(t2, 0)
        // The abandoned offer was rolled back before the ICE-restart offer was created,
        // and the pending publication was carried over to the new connection.
        XCTAssertEqual(peer.rollbacks, 1)
        XCTAssertEqual(o.strings("publications", "source"), ["camera", "microphone"])
        let result = try await mic.value()
        XCTAssertEqual(result.sid, "tr_a_2")
    }

    func testFallsBackToAFreshSessionWhenTheServerAnswersResumedFalse() async throws {
        let t = try await established()
        let old = peer
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        await waitUntil("join") { !t2.sent("join").isEmpty }
        XCTAssertNotNil(t2.sent("join")[0]["resume"])

        // The server could not resume: a normal join with new sids for everything.
        let ben2 = Fixture.participant("pa_ben2", "user-7", tracks: [Fixture.track("tr_ben_cam2")])
        try await completeJoin(1, sid: "pa_local2", resumed: false, participants: [ben2])
        let o = try await answer(t2, 0, label: "b")
        await events.wait("reconnected(false)")

        // The old PeerConnection is discarded.
        XCTAssertTrue(old.isClosed)
        XCTAssertEqual(peers.peers.count, 2)
        XCTAssertFalse(peer === old)
        XCTAssertEqual(peer.offers, [false])
        // Republished and resubscribed, with the complete state in one offer.
        XCTAssertEqual(o.strings("publications", "source"), ["camera"])
        XCTAssertEqual(o.strings("subscriptions", "trackSid"), ["tr_ben_cam2"])
        await events.wait("localTrackPublished(tr_b_0)")
        await events.wait("trackSubscribed(tr_ben_cam2)")
        XCTAssertEqual(events.count("localTrackUnpublished(tr_a_1)"), 1)
        XCTAssertEqual(events.count("trackUnpublished(tr_ben_cam)"), 1)
        XCTAssertEqual(events.count("trackUnsubscribed(tr_ben_cam)"), 1)
        XCTAssertEqual(events.count("session(pa_local2,resumed=false)"), 1)
        // The identity is the same person: updated, not left and joined.
        XCTAssertEqual(events.count("participantLeft"), 0)
        XCTAssertEqual(events.count("participantUpdated(user-7)"), 1)
    }

    func testRestoresExplicitSubscriptionsAndQualityAfterAFreshRejoin() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        let engine = self.engine!
        await engine.setQuality(trackSid: "tr_ben_cam", quality: .low)
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        try await answer(t, 0)
        _ = try await sub.value()

        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let ben2 = Fixture.participant("pa_ben2", "user-7", tracks: [
            Fixture.track("tr_cam2"),
            Fixture.track("tr_mic2", kind: "audio", source: "microphone", moderation: "off"),
        ])
        try await completeJoin(1, sid: "pa_local2", resumed: false, participants: [ben2])
        let o = try await answer(server.transports[1], 0)
        // Only what was subscribed comes back, by identity and source, with its quality.
        XCTAssertEqual(o.strings("subscriptions", "trackSid"), ["tr_cam2"])
        XCTAssertEqual(o.entries("subscriptions")[0]["quality"] as? String, "low")
    }

    func testAsksTheTokenProviderWhenTheOriginalTokenHasExpired() async throws {
        // Expired by the test clock (which starts at 1 800 000 000 000 ms).
        token = Fixture.token(exp: 1_700_000_000)
        let replacement = Fixture.token(exp: 1_900_000_000)
        let box = TokenBox(replacement)
        let t = try await connect(options: EngineOptions(tokenProvider: { try box.next() }))
        XCTAssertEqual(box.calls, 0, "the provider is not consulted for the first join")
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        await waitUntil("join") { !t2.sent("join").isEmpty }
        XCTAssertEqual(box.calls, 1)
        XCTAssertEqual(t2.sent("join")[0]["token"] as? String, replacement)
        // Still a resume: a new token for the same identity is accepted.
        XCTAssertNotNil(t2.sent("join")[0]["resume"])
        try await completeJoin(1, resumed: true)
        await events.wait("reconnected(true)")
    }

    func testFetchesANewTokenAndJoinsOnceAfter4401() async throws {
        let replacement = Fixture.token(room: "standup", extra: ["jti": "second"])
        let box = TokenBox(replacement)
        let t = try await connect(options: EngineOptions(tokenProvider: { try box.next() }))
        t.serverClose(4401)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        await waitUntil("join") { !t2.sent("join").isEmpty }
        XCTAssertEqual(t2.sent("join")[0]["token"] as? String, replacement)
        XCTAssertEqual(box.calls, 1)
        // Rejected again: do not loop.
        t2.push(["type": "error", "replyTo": t2.sent("join")[0].id, "code": "unauthorized", "message": "bad signature", "fatal": true])
        t2.serverClose(4401)
        await events.wait("reconnecting", count: 2)
        await clock.fireWhenPending(.reconnectDelay)
        await events.wait("disconnected(unauthorized,unauthorized)")
        XCTAssertEqual(box.calls, 1)
        XCTAssertEqual(server.transports.count, 2)
    }

    func testATokenProviderThatNeverAnswersTimesOutAfterTenSeconds() async throws {
        // The provider ignores cancellation and does not return.
        let hold = Hold()
        defer { hold.release() }
        let t = try await connect(options: EngineOptions(tokenProvider: {
            await hold.wait()
            return "never"
        }))
        t.serverClose(4401)
        await clock.fireWhenPending(.reconnectDelay)
        let waited = await clock.fireWhenPending(.tokenProvider)
        XCTAssertEqual(waited, 10_000)
        await events.wait("disconnected(unauthorized,timeout)")
        XCTAssertEqual(server.transports.count, 1, "no join without a token")
    }

    func testATokenProviderThatAnswersInTimeIsNotCutShort() async throws {
        let replacement = Fixture.token(room: "standup", extra: ["jti": "second"])
        let box = TokenBox(replacement)
        let t = try await connect(options: EngineOptions(tokenProvider: { try box.next() }))
        t.serverClose(4401)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        await waitUntil("join") { !t2.sent("join").isEmpty }
        XCTAssertEqual(t2.sent("join")[0]["token"] as? String, replacement)
        // The deadline's timer is gone once the provider answered.
        await waitUntil("no token timer") { self.clock.pending(.tokenProvider).isEmpty }
    }

    func testEndsWithUnauthorizedWhenTheTokenIsRejectedAndThereIsNoProvider() async throws {
        let t = try await connect()
        t.serverClose(4401)
        await events.wait("disconnected(unauthorized,unauthorized)")
        XCTAssertEqual(server.transports.count, 1)
        XCTAssertEqual(events.count("reconnecting"), 0)
        XCTAssertTrue(peer.isClosed)
    }

    func testJoinsAfreshAfterServerRestartAfterARandomDelayWithinHalfTheGracePeriod() async throws {
        let box = TokenBox(Fixture.token(extra: ["jti": "after-restart"]))
        let t = try await established(options: EngineOptions(tokenProvider: { try box.next() }))
        let old = peer
        clock.setRandom(0.5)
        t.push(["type": "serverRestart", "graceMs": 30000])
        // Uniform in [0, graceMs / 2]: with random = 0.5 that is 7500 ms.
        await waitUntil("drain timer") { !self.clock.pending(.drainDelay).isEmpty }
        XCTAssertEqual(clock.pending(.drainDelay), [7500])
        // A second announcement does not start a second timer.
        t.push(["type": "serverRestart", "graceMs": 30000])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(clock.pending(.drainDelay).count, 1)
        // Media keeps flowing until then: still connected, same PeerConnection.
        XCTAssertEqual(events.count("reconnecting"), 0)
        XCTAssertFalse(old.isClosed)

        clock.fire(.drainDelay)
        // Presented as a reconnection, immediately (no backoff), not as leaving the room.
        await events.wait("reconnecting(1,0)")
        let t2 = try await connection(1)
        await waitUntil("fresh join") { !t2.sent("join").isEmpty }
        // The old session is released cleanly and the socket closed by the client.
        XCTAssertEqual(t.sent("leave").count, 1)
        XCTAssertNotNil(t.clientCloseCode)
        // No resume: the state lives on the draining node. A fresh token is fetched once.
        XCTAssertNil(t2.sent("join")[0]["resume"])
        XCTAssertEqual(box.calls, 1)
        XCTAssertEqual(t2.sent("join")[0]["token"] as? String, box.value)

        let ben2 = Fixture.participant("pa_ben2", "user-7", tracks: [Fixture.track("tr_ben_cam2")])
        try await completeJoin(1, sid: "pa_local2", resumed: false, participants: [ben2])
        let o = try await answer(t2, 0, label: "b")
        await events.wait("reconnected(false)")
        XCTAssertTrue(old.isClosed)
        XCTAssertEqual(peers.peers.count, 2)
        XCTAssertEqual(o.strings("publications", "source"), ["camera"])
        XCTAssertEqual(o.strings("subscriptions", "trackSid"), ["tr_ben_cam2"])
        await events.wait("localTrackPublished(tr_b_0)")
        XCTAssertEqual(events.count("disconnected"), 0)
        XCTAssertEqual(events.count("session(pa_local2,resumed=false)"), 1)
    }

    func testRejoinsWithoutResumeWhenTheDrainedNodeClosesWith4002First() async throws {
        let t = try await established()
        clock.setRandom(1)
        t.serverClose(4002)
        // "Immediately, small jitter".
        await events.wait("reconnecting(1,250)")
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        await waitUntil("join") { !t2.sent("join").isEmpty }
        XCTAssertNil(t2.sent("join")[0]["resume"])
        XCTAssertEqual(t2.sent("join")[0]["token"] as? String, token)
    }

    func testUnknown4xxxCloseCodesAndFinalCodesDoNotRetry() async throws {
        let t = try await connect()
        t.serverClose(4999)
        await events.wait("disconnected(unknown,")
        XCTAssertEqual(server.transports.count, 1)
        XCTAssertEqual(events.count("reconnecting"), 0)
    }

    func testKickedIsFinalAndCarriesTheAdvisoryMessage() async throws {
        let t = try await connect()
        t.push(["type": "kicked", "reason": "moderation", "message": "Removed by video moderation"])
        t.serverClose(4000)
        await events.wait("disconnected(kicked,forbidden)")
        XCTAssertEqual(server.transports.count, 1)
        let e = disconnectError()
        XCTAssertEqual(e?.reason, "moderation")
        XCTAssertEqual(e?.message, "Removed by video moderation")
        XCTAssertEqual(e?.retryable, false)
    }

    func testTheKickedReasonAndMessageAreKeptForEveryCloseCode() async throws {
        // `room_closed` comes with close 4001: not an error of the participant, but the reason
        // and the message are still there.
        let t = try await connect()
        t.push(["type": "kicked", "reason": "room_closed", "message": "The room was closed"])
        t.serverClose(4001)
        await events.wait("disconnected(room_closed,not_connected)")
        XCTAssertEqual(disconnectError()?.reason, "room_closed")
        XCTAssertEqual(disconnectError()?.message, "The room was closed")
    }

    func testAFreeAllowanceCloseCarriesItsReasonWithForbidden() async throws {
        let t = try await connect()
        t.push(["type": "kicked", "reason": "free_allowance_exhausted", "message": "The free allowance is used up"])
        t.serverClose(4403)
        await events.wait("disconnected(forbidden,forbidden)")
        XCTAssertEqual(disconnectError()?.reason, "free_allowance_exhausted")
        XCTAssertEqual(disconnectError()?.message, "The free allowance is used up")
        XCTAssertEqual(server.transports.count, 1)
    }

    func testAKickWithoutAMessageStillNamesItsReason() async throws {
        let t = try await connect()
        t.push(["type": "kicked", "reason": "banned"])
        t.serverClose(4000)
        await events.wait("disconnected(kicked,forbidden)")
        XCTAssertEqual(disconnectError()?.reason, "banned")
        XCTAssertFalse(disconnectError()?.message.isEmpty ?? true)
    }

    func testAKickedWhoseCloseIsADropEndsTheRoomInsteadOfRejoining() async throws {
        // the socket went before the close frame. The server is done with us all the
        // same; the Android SDK does the same (O4MobileTest).
        let t = try await connect()
        t.push(["type": "kicked", "reason": "kicked", "message": "Removed by the host"])
        t.serverClose(1006)
        await events.wait("disconnected(kicked,forbidden)")
        XCTAssertEqual(disconnectError()?.reason, "kicked")
        XCTAssertEqual(server.transports.count, 1)
        XCTAssertEqual(events.count("reconnecting"), 0)
    }

    func testTheReasonOfAKickedPicksTheEndWhenTheCloseIsADrop() async throws {
        let t = try await connect()
        t.push(["type": "kicked", "reason": "replaced"])
        t.serverClose(1006)
        await events.wait("disconnected(replaced,")
        XCTAssertEqual(server.transports.count, 1)
        XCTAssertEqual(ClosePolicy.closeCode(forKicked: "room_closed"), 4001)
        XCTAssertEqual(ClosePolicy.closeCode(forKicked: "account_suspended"), 4403)
        XCTAssertEqual(ClosePolicy.closeCode(forKicked: "free_allowance_exhausted"), 4403)
        XCTAssertEqual(ClosePolicy.closeCode(forKicked: "moderation"), 4000)
        XCTAssertEqual(ClosePolicy.closeCode(forKicked: "something_new"), 4000)
    }

    func testARefusedRejoinWhoseCloseFrameIsNotSeenIsNotRetried() async throws {
        // A fatal `forbidden` on a rejoin is final even when its close frame never arrives: the
        // error alone implies 4403 (the Web and Android SDKs do the same).
        let t = try await connect()
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t2 = try await connection(1)
        await waitUntil("join") { !t2.sent("join").isEmpty }
        t2.push([
            "type": "error", "replyTo": t2.sent("join")[0].id, "code": "forbidden",
            "reason": "room_resolution_mismatch", "message": "the room is open with another maxResolution", "fatal": true,
        ])
        // No close frame: the engine stops waiting for it.
        await clock.fireWhenPending(.closeWait)
        await events.wait("disconnected(forbidden,forbidden)")
        XCTAssertEqual(disconnectError()?.reason, "room_resolution_mismatch")
        XCTAssertEqual(events.count("reconnecting"), 1)
        XCTAssertEqual(server.transports.count, 2)
    }

    func testReplacedAndRoomClosedAreFinal() async throws {
        let t = try await connect()
        t.serverClose(4003)
        await events.wait("disconnected(replaced,-)")
        XCTAssertEqual(server.transports.count, 1)
    }

    func testWaitsRetryAfterAfter4429AndReportsRateLimited() async throws {
        let t = try await connect()
        clock.setRandom(0.5)
        t.push(["type": "error", "code": "rate_limited", "message": "too many messages", "fatal": true, "retryAfter": 2])
        t.serverClose(4429)
        // Never earlier than the server asked, plus the usual backoff.
        await events.wait("reconnecting(1,2150)")
        XCTAssertEqual(events.count("rateLimited(2000)"), 1)
    }

    func testBacksOffFromTwoSecondsWhenTheRegionIsAtCapacity() async throws {
        let t = try await connect()
        clock.setRandom(1)
        t.serverClose(4503)
        await events.wait("reconnecting(1,2000)")
    }

    func testGivesUpWithReconnectFailedAfterMaxAttempts() async throws {
        let t = try await connect(options: EngineOptions(reconnect: ReconnectPolicy(maxAttempts: 2)))
        server.refuse = true
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        await events.wait("reconnecting", count: 2)
        await clock.fireWhenPending(.reconnectDelay)
        await events.wait("disconnected(reconnect_failed,connection_failed)")
        XCTAssertEqual(server.transports.count, 3)
    }

    func testWithReconnectionDisabledARetryableCloseEndsTheRoom() async throws {
        let t = try await connect(options: EngineOptions(reconnect: nil))
        t.push(["type": "serverRestart", "graceMs": 30000])
        t.serverClose(4002)
        await events.wait("disconnected(server_restart,-)")
        XCTAssertEqual(clock.requested(.drainDelay), [])
        XCTAssertEqual(server.transports.count, 1)
    }

    func testStopsResumingOnceTheResumeWindowHasPassed() async throws {
        let t = try await established()
        server.refuse = true
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        await events.wait("reconnecting", count: 2)
        // More than resumeWindowMs after the drop.
        clock.advance(ms: 61_000)
        server.refuse = false
        await clock.fireWhenPending(.reconnectDelay)
        let t3 = try await connection(2)
        await waitUntil("join") { !t3.sent("join").isEmpty }
        XCTAssertNil(t3.sent("join")[0]["resume"])
    }

    func testTreatsASilentServerAsADeadConnectionAndResumes() async throws {
        let t = try await connect()
        // First tick: a ping goes out.
        let interval = await clock.fireWhenPending(.keepalive)
        XCTAssertEqual(interval, 10_000)
        await waitUntil("ping") { t.sent("ping").count == 1 }
        // Nothing at all for 2 x pingIntervalMs.
        await clock.fireWhenPending(.keepalive)
        await events.wait("reconnecting")
        XCTAssertNotNil(t.clientCloseCode)
        XCTAssertEqual(t.sent("ping").count, 1)
    }

    func testAnsweredPingsKeepTheConnectionAndMeasureTheRoundTrip() async throws {
        let t = try await connect()
        await clock.fireWhenPending(.keepalive)
        await waitUntil("ping") { t.sent("ping").count == 1 }
        let ts = try XCTUnwrap(t.sent("ping")[0]["ts"] as? Double)
        clock.advance(ms: 40)
        t.push(["type": "pong", "ts": ts, "serverTime": ts + 20])
        let engine = self.engine!
        var rtt: Double?
        for _ in 0..<1000 {
            rtt = await engine.signalingRttMs
            if rtt != nil { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(rtt, 40)
        await clock.fireWhenPending(.keepalive)
        await waitUntil("second ping") { t.sent("ping").count == 2 }
        XCTAssertEqual(events.count("reconnecting"), 0)
    }

    func testTreatsAnUnansweredOfferAsADeadConnection() async throws {
        let t = try await connect()
        let (_, request) = microphone()
        let mic = publish(request)
        _ = try await offer(t, 0)
        let ms = await clock.fireWhenPending(.requestTimeout)
        XCTAssertEqual(ms, ProtocolTimers.offerTimeoutMs)
        await events.wait("reconnecting")
        XCTAssertNotNil(t.clientCloseCode)
        // The publication is not failed by the drop: it is carried over.
        XCTAssertFalse(mic.isDone)
    }

    func testRefusesPublishAndSubscribeWhileReconnecting() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        t.serverClose(1006)
        await events.wait("reconnecting")
        let (media, request) = camera()
        let e = await publish(request).error()
        XCTAssertEqual(e?.code, .notConnected)
        XCTAssertTrue(media.isStopped)
        let engine = self.engine!
        let s = await Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }.error()
        XCTAssertEqual(s?.code, .notConnected)
        let stats = await Outcome { try await engine.stats() }.error()
        XCTAssertEqual(stats?.code, .notConnected)
    }
}

// MARK: - Pushback, forward compatibility, disconnect, stats, logging

final class EngineMiscTests: EngineTestCase {
    func testEmitsRateLimitedAndLimitExceededForNonFatalErrorsAndStaysConnected() async throws {
        let t = try await connect()
        t.push(["type": "error", "code": "rate_limited", "message": "slow down", "fatal": false, "retryAfter": 3])
        t.push(["type": "error", "code": "limit_exceeded", "message": "too many publishers", "fatal": false, "limit": "publishers_per_room"])
        t.push(["type": "error", "code": "limit_exceeded", "message": "generic", "fatal": false])
        await events.wait("limitExceeded", count: 2)
        XCTAssertEqual(events.count("rateLimited(3000)"), 1)
        XCTAssertEqual(events.count("limitExceeded(publishers_per_room)"), 1)
        XCTAssertEqual(events.count("limitExceeded(unknown)"), 1)
        let state = await engine.currentState
        XCTAssertEqual(state, .connected)
    }

    func testReportsTheLimitTheServerNamesForARejectedEntry() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        let engine = self.engine!
        // A rejected publication: `rejected[].limit` is passed on as it is.
        let (_, request) = camera()
        let cam = publish(request)
        let o = try await offer(t, 0)
        let camMid = o.strings("publications", "mid")[0]
        t.push(["type": "answer", "replyTo": o.id, "sdp": "v=0", "publications": [], "rejected": [["mid": camMid, "code": "limit_exceeded", "limit": "publish_tracks"]]])
        let refused = await cam.error()
        XCTAssertEqual(refused?.code, .limitExceeded)
        XCTAssertEqual(refused?.limit, "publish_tracks")
        await events.wait("limitExceeded(publish_tracks)")

        // A value this SDK version does not know is accepted and passed on unchanged.
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_ben_cam") }
        let o2 = try await offer(t, 1)
        let subMid = o2.strings("subscriptions", "mid")[0]
        t.push(["type": "answer", "replyTo": o2.id, "sdp": "v=0", "publications": [], "rejected": [["mid": subMid, "code": "limit_exceeded", "limit": "a_limit_from_the_future"]]])
        let refusedSub = await sub.error()
        XCTAssertEqual(refusedSub?.limit, "a_limit_from_the_future")
        await events.wait("limitExceeded(a_limit_from_the_future)")

        // A server that predates the member: a subscription is subject to one limit only.
        let sub2 = Outcome { try await engine.subscribe(trackSid: "tr_ben_mic") }
        let o3 = try await offer(t, 2)
        let micMid = o3.strings("subscriptions", "mid")[0]
        t.push(["type": "answer", "replyTo": o3.id, "sdp": "v=0", "publications": [], "rejected": [["mid": micMid, "code": "limit_exceeded"]]])
        let refusedMic = await sub2.error()
        XCTAssertEqual(refusedMic?.limit, "subscribe_tracks")
        await events.wait("limitExceeded(subscribe_tracks)")
        XCTAssertEqual(events.count("limitExceeded"), 3)
    }

    func testARefusedJoinNamesTheLimit() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await connection(0)
        await waitUntil("join") { !t.sent("join").isEmpty }
        t.push([
            "type": "error", "replyTo": t.sent("join")[0].id, "code": "limit_exceeded",
            "message": "the room is full", "fatal": true, "limit": "room_participants",
        ])
        t.serverClose(4403)
        let e = await outcome.error()
        XCTAssertEqual(e?.code, .limitExceeded)
        XCTAssertEqual(e?.limit, "room_participants")
        XCTAssertEqual(server.transports.count, 1)
    }

    func testIgnoresUnknownMessageTypesUnknownFieldsTheReservedRelayFieldAndBadFrames() async throws {
        let t = try await connect()
        t.pushRaw("not json at all")
        t.pushRaw("[1,2,3]")
        t.pushRaw("{\"no\":\"type\"}")
        t.push(["type": "somethingFromTheFuture", "payload": ["x": 1]])
        t.push(["type": "participantJoined", "relay": ["via": "ams"], "future": true, "participant": Fixture.participant("pa_ben", "user-7")])
        // A participant with a track of an unknown source: the participant is kept, the track skipped.
        t.push(["type": "trackPublished", "participantSid": "pa_ben", "track": Fixture.track("tr_holo", source: "hologram")])
        // Malformed known messages are dropped.
        t.push(["type": "trackPublished", "participantSid": "pa_ben"])
        t.push(["type": "participantLeft"])
        t.push(["type": "moderationStatus", "available": true, "failMode": "open"])
        await events.wait("moderationStatus")
        XCTAssertEqual(events.count("participantJoined(user-7)"), 1)
        XCTAssertEqual(events.count("trackPublished"), 0)
        XCTAssertEqual(events.count("participantLeft"), 0)
        let state = await engine.currentState
        XCTAssertEqual(state, .connected)
    }

    func testAnUnknownParticipantLeftReasonStillRemovesTheParticipant() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: [ben])
        t.push(["type": "participantLeft", "participantSid": "pa_ben", "reason": "abducted"])
        // Passed through as the server sent it.
        await events.wait("participantLeft(user-7,abducted)")
        XCTAssertEqual(events.count("trackUnpublished"), 2)
    }

    func testDisconnectLeavesStopsCapturedTracksAndIsIdempotent() async throws {
        let t = try await connect(participants: [ben])
        try await answer(t, 0)
        let (media, request) = camera()
        let cam = publish(request)
        try await answer(t, 1)
        _ = try await cam.value()
        let appOwned = FakeLocalMedia(.audio)
        let mic = publish(PublishRequest(media: appOwned, source: .microphone, owned: false))
        try await answer(t, 2)
        _ = try await mic.value()

        await engine.disconnect()
        await events.wait("disconnected(client_initiated,-)")
        XCTAssertEqual(t.sent("leave").count, 1)
        XCTAssertEqual(t.clientCloseCode, 1000)
        XCTAssertTrue(peer.isClosed)
        XCTAssertTrue(media.isStopped)
        XCTAssertFalse(appOwned.isStopped, "the SDK never stops a track it did not capture")
        // Safe to call again; `disconnected` fires exactly once.
        await engine.disconnect()
        await engine.disconnect()
        XCTAssertEqual(events.count("disconnected"), 1)
        XCTAssertEqual(t.sent("leave").count, 1)
        let e = await publish(camera().1).error()
        XCTAssertEqual(e?.code, .notConnected)
    }

    func testDisconnectCancelsAReconnectInProgressAndRejectsPendingOperations() async throws {
        let t = try await connect()
        let (media, request) = camera()
        let cam = publish(request)
        _ = try await offer(t, 0)
        t.serverClose(1006)
        await events.wait("reconnecting")
        await engine.disconnect()
        let e = await cam.error()
        XCTAssertEqual(e?.code, .aborted)
        XCTAssertTrue(media.isStopped)
        await events.wait("disconnected(client_initiated,-)")
        // The backoff sleep was cancelled; no further connection is attempted.
        await waitUntil("backoff cancelled") { self.clock.pending(.reconnectDelay).isEmpty }
        XCTAssertEqual(server.transports.count, 1)
    }

    func testDisconnectWhileRejoiningLeavesTheSession() async throws {
        let first = try await connect()
        first.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        let t = try await connection(1)
        await waitUntil("join") { !t.sent("join").isEmpty }
        await engine.disconnect()
        await events.wait("disconnected(client_initiated,-)")
        XCTAssertEqual(t.sent.compactMap { $0["type"] as? String }, ["join", "leave"])
        XCTAssertEqual(t.clientCloseCode, 1000)
    }

    func testNormalisesStatsFromTheSelectedCandidatePair() async throws {
        try await connect()
        peer.setStats([
            StatEntry(id: "T", type: "transport", values: ["selectedCandidatePairId": .string("P")]),
            StatEntry(id: "P", type: "candidate-pair", values: ["localCandidateId": .string("L"), "currentRoundTripTime": .number(0.05)]),
            StatEntry(id: "L", type: "local-candidate", values: ["candidateType": .string("relay"), "protocol": .string("udp")]),
            StatEntry(id: "O", type: "outbound-rtp", values: ["bytesSent": .number(0), "packetsSent": .number(0)]),
        ])
        let first = try await engine.stats()
        XCTAssertEqual(first.rttMs, 50)
        XCTAssertEqual(first.connectionType, .relay)
        XCTAssertEqual(first.bitrateUp, 0)

        clock.advance(ms: 2000)
        peer.setStats([
            StatEntry(id: "T", type: "transport", values: ["selectedCandidatePairId": .string("P")]),
            StatEntry(id: "P", type: "candidate-pair", values: ["localCandidateId": .string("L"), "currentRoundTripTime": .number(0.05)]),
            StatEntry(id: "L", type: "local-candidate", values: ["candidateType": .string("relay"), "protocol": .string("udp")]),
            StatEntry(id: "O", type: "outbound-rtp", values: ["bytesSent": .number(250_000), "packetsSent": .number(100)]),
        ])
        let second = try await engine.stats()
        XCTAssertEqual(second.bitrateUp, 1_000_000)
    }

    func testReportsLocalConnectionQualityChanges() async throws {
        try await connect()
        peer.emit(.iceState(.connected))
        peer.setStats([
            StatEntry(id: "T", type: "transport", values: ["selectedCandidatePairId": .string("P")]),
            StatEntry(id: "P", type: "candidate-pair", values: ["localCandidateId": .string("L"), "currentRoundTripTime": .number(0.5)]),
        ])
        let ms = await clock.fireWhenPending(.qualityMonitor)
        XCTAssertEqual(ms, 5000)
        await events.wait("connectionQuality(poor)")
        peer.setStats([
            StatEntry(id: "T", type: "transport", values: ["selectedCandidatePairId": .string("P")]),
            StatEntry(id: "P", type: "candidate-pair", values: ["localCandidateId": .string("L"), "currentRoundTripTime": .number(0.02)]),
        ])
        await clock.fireWhenPending(.qualityMonitor)
        await events.wait("connectionQuality(excellent)")
        XCTAssertEqual(events.count("connectionQuality"), 2)
    }

    func testNeverPrintsTokensResumeTokensSDPOrTurnCredentialsEvenAtDebugLevel() async throws {
        let replacement = Fixture.token(extra: ["jti": "replacement"])
        let box = TokenBox(replacement)
        let t = try await connect(
            options: EngineOptions(tokenProvider: { try box.next() }), logLevel: .debug, participants: [ben])
        try await answer(t, 0)
        let (_, request) = camera()
        let cam = publish(request)
        try await answer(t, 1)
        _ = try await cam.value()
        t.push(["type": "negotiate", "iceRestart": true, "iceServers": Fixture.iceServers, "reason": "credentials_refresh"])
        try await answer(t, 2)
        t.push(["type": "error", "code": "internal", "message": "boom", "fatal": false])
        t.pushRaw("garbage \(token)")
        // A drop, a rejected token, a new one from the provider.
        t.serverClose(4401)
        await clock.fireWhenPending(.reconnectDelay)
        try await completeJoin(1, resumed: true, participants: [ben])
        await events.wait("reconnected(true)")
        await engine.disconnect()

        let text = logs.text
        XCTAssertTrue(logs.lines.count > 5, "debug logging should be chatty")
        for secret in [
            String(token.split(separator: ".")[1]),
            String(replacement.split(separator: ".")[1]),
            "rt_0123456789abcdef",
            "ice-pwd",
            "fakepassword",
            "serverpassword",
            "turn-credential-secret",
            "IN IP4",
        ] {
            XCTAssertFalse(text.contains(secret), "the log contains \(secret.prefix(12))")
        }
    }

    func testPrintsNothingBelowTheConfiguredLevel() async throws {
        let t = try await connect(logLevel: .error, participants: [ben])
        try await answer(t, 0)
        t.push(["type": "error", "code": "internal", "message": "boom", "fatal": false])
        t.serverClose(1006)
        await events.wait("reconnecting")
        XCTAssertEqual(logs.lines, [])
    }
}

// MARK: - Room limits, audio-only rooms, message permission

final class EngineLimitsTests: EngineTestCase {
    func testTheRoomLimitsAreExposedIncludingMaxResolution() async throws {
        try await connect(maxResolution: "1080p")
        let limits = await engine.currentLimits
        XCTAssertEqual(limits.maxResolution, "1080p")
        XCTAssertEqual(limits.maxMessageBytes, 65536)
        XCTAssertEqual(limits.maxPublishTracks, 4)
        XCTAssertEqual(limits.maxCameraBitrate, 1_500_000)
        XCTAssertEqual(lastSession()?.limits, limits)
    }

    func testWithoutMaxResolutionTheRoomIs720p() async throws {
        try await connect()
        let limits = await engine.currentLimits
        XCTAssertEqual(limits.maxResolution, "720p")
        XCTAssertFalse(limits.isAudioOnly)
    }

    func testTheLimitsAreUpdatedOnAResume() async throws {
        let t = try await connect(maxResolution: "1080p")
        t.serverClose(1006)
        await clock.fireWhenPending(.reconnectDelay)
        try await completeJoin(1, resumed: true, maxCameraBitrate: 900_000, maxResolution: "720p")
        await events.wait("reconnected(true)")
        let limits = await engine.currentLimits
        XCTAssertEqual(limits.maxResolution, "720p")
        XCTAssertEqual(limits.maxCameraBitrate, 900_000)
        XCTAssertEqual(lastSession()?.limits.maxResolution, "720p")
        XCTAssertEqual(lastSession()?.resumed, true)
    }

    func testAnAudioOnlyRoomRefusesVideoBeforeCapturing() async throws {
        let t = try await connect(maxResolution: "audio")
        for source in [TrackSource.camera, .screen] {
            do {
                try await engine.preflightPublish(source: source, kind: .video)
                XCTFail("\(source) was allowed in an audio-only room")
            } catch let e as PurpleumeError {
                XCTAssertEqual(e.code, .forbidden)
            }
        }
        // A video track supplied by the application is refused too, and stopped when owned.
        let (media, request) = camera()
        let e = await publish(request).error()
        XCTAssertEqual(e?.code, .forbidden)
        XCTAssertTrue(media.isStopped)
        XCTAssertEqual(t.sent("offer").count, 0)
        // Audio is fine.
        try await engine.preflightPublish(source: .microphone, kind: .audio)
        let (_, mic) = microphone()
        let pub = publish(mic)
        try await answer(t, 0)
        _ = try await pub.value()
    }

    func testCanSendMessagesNeedsJoinedData() async throws {
        // No `joined.data`: messages are not offered for this session, whatever the grants say.
        try await connect(grants: ["publish": true, "subscribe": true, "message": true])
        XCTAssertEqual(lastSession()?.permissions.canSendMessages, false)
    }

    func testCanSendMessagesWithAnOffer() async throws {
        try makeEngine()
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        try await completeJoin(0, data: ["ticket": "tk_1", "maxPayloadBytes": 4096])
        _ = try await outcome.value()
        XCTAssertEqual(lastSession()?.permissions.canSendMessages, true)
    }
}
