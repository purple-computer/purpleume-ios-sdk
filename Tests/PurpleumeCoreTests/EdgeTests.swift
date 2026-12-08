import Foundation
import XCTest
@testable import PurpleumeCore

// Choosing among a region's edge media nodes, its cores (a cover) and its own URL
// (`ConnectOptions.edge`), and what the engine does with the choice. Ported from
// sdk/js/test/edge.test.ts.

private let homeURL = URL(string: "wss://sjc.rtc.purpleume.com/rtc?v=1")!
private let e1URL = URL(string: "wss://sjc-e1.rtc.purpleume.com/rtc?v=1")!
private let e2URL = URL(string: "wss://sjc-e2.rtc.purpleume.com/rtc?v=1")!
/// The cores of global: Fremont (the same node as the sjc home) and Amsterdam.
private let c1URL = homeURL
private let c2URL = URL(string: "wss://ams.rtc.purpleume.com/rtc?v=1")!
private let globalURL = URL(string: "wss://global.rtc.purpleume.com/rtc?v=1")!

private let pings: [String: String] = [
    homeURL.absoluteString: "https://sjc.rtc.purpleume.com/ping",
    e1URL.absoluteString: "https://sjc-e1.rtc.purpleume.com/ping",
    e2URL.absoluteString: "https://sjc-e2.rtc.purpleume.com/ping",
    c2URL.absoluteString: "https://ams.rtc.purpleume.com/ping",
]

private func listed(_ url: URL) -> String {
    // As the server lists them: without the protocol version.
    url.absoluteString.replacingOccurrences(of: "?v=1", with: "")
}

private func region(edges: [URL] = [e1URL, e2URL]) -> RegionInfo {
    RegionInfo(
        id: "sjc",
        name: "San Jose, US",
        status: .available,
        pingUrl: pings[homeURL.absoluteString]!,
        moderationMode: .local,
        moderationProcessedIn: nil,
        rtcUrl: listed(homeURL),
        edges: edges.enumerated().map { i, url in
            EdgeInfo(id: "sjc-e\(i + 1)", name: "Edge \(i + 1)", rtcUrl: listed(url), pingUrl: pings[url.absoluteString]!)
        })
}

/// The global entry as described in the plan (6.1): its own URL, its cores and its edges.
private func globalWithCores(
    edges: [URL] = [e1URL, e2URL],
    sjc: RegionInfo.Status = .available,
    ams: RegionInfo.Status = .available
) -> RegionInfo {
    let base = region(edges: edges)
    return RegionInfo(
        id: "global",
        name: "Global",
        status: .available,
        pingUrl: base.pingUrl,
        moderationMode: .local,
        moderationProcessedIn: nil,
        rtcUrl: listed(globalURL),
        edges: base.edges,
        cores: [
            RegionCore(id: "sjc", name: "Fremont", status: sjc, rtcUrl: listed(c1URL), pingUrl: pings[c1URL.absoluteString]!),
            RegionCore(id: "ams", name: "Amsterdam", status: ams, rtcUrl: listed(c2URL), pingUrl: pings[c2URL.absoluteString]!),
        ])
}

/// An older server's global entry: no cores.
private func globalWithoutCores(edges: [URL] = [e1URL, e2URL]) -> RegionInfo {
    let base = region(edges: edges)
    return RegionInfo(
        id: "global", name: "Global", status: .available, pingUrl: base.pingUrl, moderationMode: .local,
        moderationProcessedIn: nil, rtcUrl: base.rtcUrl, edges: base.edges)
}

private func urls(_ list: [ConnectionInfo]) -> [String] {
    list.map { $0.url.absoluteString }
}

/// How a node answers a measurement.
private enum Probe: Sendable {
    case ok(Double, load: Double? = nil)
    case fail
    case hang
}

/// A scripted network for `EdgeChooser`.
private final class Network: @unchecked Sendable {
    private let lock = NSLock()
    private let probes: [String: Probe]
    private let regions: [RegionInfo]?
    private var _measured: [String] = []
    private var _listed = 0
    private var _clock = 0.0

    init(_ probes: [URL: Probe], regions: [RegionInfo]? = [region()]) {
        var byPing: [String: Probe] = [:]
        for (url, probe) in probes { byPing[pings[url.absoluteString]!] = probe }
        self.probes = byPing
        self.regions = regions
    }

    var measured: [String] { lock.lock(); defer { lock.unlock() }; return _measured }
    var listedCount: Int { lock.lock(); defer { lock.unlock() }; return _listed }
    var clock: Double {
        get { lock.lock(); defer { lock.unlock() }; return _clock }
        set { lock.lock(); _clock = newValue; lock.unlock() }
    }

    func fetch() throws -> [RegionInfo] {
        lock.lock()
        _listed += 1
        lock.unlock()
        guard let regions = regions else { throw PurpleumeError(.connectionFailed, "offline") }
        return regions
    }

    func measure(_ ping: String) async throws -> (rttMs: Double, loadPct: Double?) {
        lock.lock()
        _measured.append(ping)
        let probe = probes[ping] ?? .fail
        lock.unlock()
        switch probe {
        case .ok(let rtt, let load):
            return (rtt, load)
        case .fail:
            throw PurpleumeError(.connectionFailed, "unreachable")
        case .hang:
            try await Task.sleep(nanoseconds: 30_000_000_000)
            throw PurpleumeError(.timeout, "no answer")
        }
    }

    lazy var chooser: EdgeChooser = EdgeChooser(
        fetchRegions: { [unowned self] _ in try self.fetch() },
        measureNode: { [unowned self] ping, _, _ in try await self.measure(ping) },
        nowMs: { [unowned self] in self.clock })

    func choose(exclude: [URL] = [], budgetMs: Int = EdgeSelection.budgetMs) async -> [ConnectionInfo] {
        await chooser.choose(region: "sjc", homeURL: homeURL, apiUrl: purpleumeDefaultAPIURL, exclude: exclude, budgetMs: budgetMs)
    }

    func chooseGlobal(exclude: [URL] = [], budgetMs: Int = EdgeSelection.budgetMs) async -> [ConnectionInfo] {
        await chooser.choose(region: "global", homeURL: globalURL, apiUrl: purpleumeDefaultAPIURL, exclude: exclude, budgetMs: budgetMs)
    }
}

final class ServerTimingLoadTests: XCTestCase {
    func testLoadIsReadAsAPercentageAndNeverCountedAsServerTime() {
        XCTAssertEqual(RttMath.parseServerLoad("app;dur=0.4, load;dur=37"), 37)
        XCTAssertEqual(RttMath.parseServerLoad("load;dur=140"), 100)
        XCTAssertEqual(RttMath.parseServerLoad("LOAD;desc=\"cpu\";dur=\"12.5\""), 12.5)
        XCTAssertNil(RttMath.parseServerLoad("app;dur=0.4"))
        XCTAssertNil(RttMath.parseServerLoad(nil))
        XCTAssertEqual(RttMath.parseServerTiming("app;dur=0.4, load;dur=37"), 0.4, accuracy: 0.0001)
        XCTAssertEqual(RttMath.parseServerTiming("load;dur=37"), 0)
        XCTAssertEqual(RttMath.parseServerTiming("app;dur=0.4, db;dur=1"), 1.4, accuracy: 0.0001)
    }

    func testTheLoadIsNotSubtractedFromTheRoundTrip() {
        let r = HTTPResult(status: 204, headers: ["server-timing": "app;dur=2, load;dur=37"], body: Data(), wallMs: 50, networkMs: 30)
        XCTAssertEqual(RttMath.roundTrip(of: r), 28, accuracy: 0.0001)
    }
}

final class EdgeSelectionTests: XCTestCase {
    private let home = ConnectionInfo(url: homeURL, via: .home)

    private func m(_ url: URL, _ via: ConnectionInfo.Via, _ rtt: Double, load: Double? = nil) -> EdgeMeasurement {
        EdgeMeasurement(endpoint: ConnectionInfo(url: url, via: via), rttMs: rtt, loadPct: load)
    }

    func testTheScoreIsTheMedianRttPlusHalfAMillisecondPerPercentOfLoad() {
        XCTAssertEqual(EdgeSelection.score(m(e1URL, .edge, 20, load: 80)), 60)
        XCTAssertEqual(EdgeSelection.score(m(e2URL, .edge, 40)), 40)
        let list = EdgeSelection.rank(home: home, measured: [m(homeURL, .home, 120), m(e1URL, .edge, 20, load: 80), m(e2URL, .edge, 40, load: 0)])
        XCTAssertEqual(urls(list), urls([ConnectionInfo(url: e2URL, via: .edge), ConnectionInfo(url: e1URL, via: .edge), home]))
        XCTAssertEqual(list[0].rttMs, 40)
    }

    func testNeverPrefersTheHomeToAnEdge() {
        XCTAssertEqual(urls(EdgeSelection.rank(home: home, measured: [m(homeURL, .home, 5), m(e1URL, .edge, 80)])),
                       [e1URL.absoluteString, homeURL.absoluteString])
    }

    func testEdgesFirstThenCoresByRttEvenWhenACoreIsCloser() {
        let g = ConnectionInfo(url: globalURL, via: .home)
        let list = EdgeSelection.rank(home: g, measured: [m(c2URL, .core, 50), m(c1URL, .core, 5, load: 99), m(e1URL, .edge, 80)])
        XCTAssertEqual(urls(list), [e1URL, c1URL, c2URL, globalURL].map { $0.absoluteString })
        XCTAssertEqual(urls(EdgeSelection.rank(home: g, measured: [m(c2URL, .core, 30)])), [c2URL, globalURL].map { $0.absoluteString })
    }

    func testAvoids90PercentLoadAndAlwaysEndsWithTheHome() {
        XCTAssertEqual(urls(EdgeSelection.rank(home: home, measured: [m(e1URL, .edge, 5, load: 90), m(e2URL, .edge, 60)])),
                       [e2URL, homeURL].map { $0.absoluteString })
        XCTAssertEqual(urls(EdgeSelection.rank(home: home, measured: [m(e1URL, .edge, 5, load: 95), m(c2URL, .core, 1)])),
                       [e1URL, c2URL, homeURL].map { $0.absoluteString })
        XCTAssertEqual(EdgeSelection.rank(home: home, measured: []), [home])
    }
}

final class EdgeChooserTests: XCTestCase {
    func testPicksTheBestScore() async {
        let net = Network([homeURL: .ok(120), e1URL: .ok(20, load: 80), e2URL: .ok(40, load: 0)])
        let list = await net.choose()
        XCTAssertEqual(urls(list), [e2URL, e1URL, homeURL].map { $0.absoluteString })
        XCTAssertEqual(list[0].via, .edge)
        XCTAssertEqual(list[0].edgeId, "sjc-e2")
        XCTAssertEqual(list[0].rttMs, 40)
    }

    func testPrefersAnyAnsweringEdgeToTheHomeWhichItDoesNotMeasure() async {
        let net = Network([homeURL: .ok(5), e1URL: .ok(80), e2URL: .ok(50)])
        let list = await net.choose()
        XCTAssertEqual(urls(list), [e2URL, e1URL, homeURL].map { $0.absoluteString })
        XCTAssertFalse(net.measured.contains(pings[homeURL.absoluteString]!))
    }

    func testAvoidsAnEdgeAt90PercentLoadUnlessNoOtherEdgeAnswers() async {
        let busy = await Network([e1URL: .ok(5, load: 95), e2URL: .ok(60)]).choose()
        XCTAssertEqual(urls(busy), [e2URL, homeURL].map { $0.absoluteString })
        let only = await Network([e1URL: .ok(5, load: 95), e2URL: .fail]).choose()
        XCTAssertEqual(urls(only), [e1URL, homeURL].map { $0.absoluteString })
    }

    func testFallsBackToTheHomeWhenEveryMeasurementOrTheRegionListFails() async {
        let fallback = [ConnectionInfo(url: homeURL, via: .home)]
        let noAnswer = await Network([:]).choose()
        XCTAssertEqual(urls(noAnswer), urls(fallback))
        XCTAssertEqual(noAnswer.first?.via, .home)
        let offline = await Network([e1URL: .ok(1)], regions: nil).choose()
        XCTAssertEqual(offline, fallback)
        let unknown = await Network([e1URL: .ok(1)], regions: []).choose()
        XCTAssertEqual(unknown, fallback)
    }

    func testDoesNotMeasureWhenTheRegionHasNoEdges() async {
        let net = Network([homeURL: .ok(10)], regions: [region(edges: [])])
        let list = await net.choose()
        XCTAssertEqual(urls(list), [homeURL.absoluteString])
        XCTAssertTrue(net.measured.isEmpty)
    }

    func testNeverTakesLongerThanItsBudget() async {
        let net = Network([homeURL: .hang, e1URL: .ok(10), e2URL: .hang])
        let started = Date()
        let list = await net.choose(budgetMs: 200)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(urls(list), [e1URL, homeURL].map { $0.absoluteString })
    }

    func testRemembersTheDecisionForAMinutePerRegion() async {
        let net = Network([homeURL: .ok(100), e1URL: .ok(10), e2URL: .ok(50)])
        _ = await net.choose()
        _ = await net.choose()
        XCTAssertEqual(net.measured.count, 2)
        XCTAssertEqual(net.listedCount, 1)
        net.clock += 61_000
        _ = await net.choose()
        XCTAssertEqual(net.measured.count, 4)
        XCTAssertEqual(net.listedCount, 2)
    }

    func testLeavesOutAnExcludedEndpointAndADrainingHomeGoesLast() async {
        let net = Network([homeURL: .ok(10), e1URL: .ok(5), e2URL: .ok(30)])
        let withoutE1 = await net.choose(exclude: [e1URL])
        XCTAssertEqual(urls(withoutE1), [e2URL, homeURL].map { $0.absoluteString })
        let withoutHome = await net.choose(exclude: [homeURL])
        XCTAssertEqual(urls(withoutHome), [e1URL, e2URL, homeURL].map { $0.absoluteString })
    }

    // --- cores (global) ------------------------------------------------------------

    func testWithEdgesAndCoresTheEdgesComeFirstThenTheCoresByRttThenTheURL() async {
        let net = Network([c1URL: .ok(5), c2URL: .ok(90), e1URL: .ok(40, load: 50), e2URL: .ok(50)], regions: [globalWithCores()])
        let list = await net.chooseGlobal()
        // E1 scores 65, E2 50.
        XCTAssertEqual(urls(list), [e2URL, e1URL, c1URL, c2URL, globalURL].map { $0.absoluteString })
        XCTAssertEqual(list[2], ConnectionInfo(url: c1URL, via: .core, rttMs: 5, coreId: "sjc"))
        XCTAssertEqual(list[4], ConnectionInfo(url: globalURL, via: .home))
        // Edges and cores are measured in the same round.
        XCTAssertEqual(net.measured.count, 4)
    }

    func testConnectsToACoreOnlyWhenNoEdgeAnswersAndDoesNotRememberIt() async {
        let net = Network([c1URL: .ok(150), c2URL: .ok(20)], regions: [globalWithCores()])
        let list = await net.chooseGlobal()
        XCTAssertEqual(urls(list), [c2URL, c1URL, globalURL].map { $0.absoluteString })
        XCTAssertEqual(list[0], ConnectionInfo(url: c2URL, via: .core, rttMs: 20, coreId: "ams"))
        _ = await net.chooseGlobal()
        XCTAssertEqual(net.measured.count, 8)
    }

    func testChoosesACoreWithoutEdgesAndLeavesOutUnavailableOrPlannedCores() async {
        let both = await Network([c1URL: .ok(20), c2URL: .ok(10)], regions: [globalWithCores(edges: [])]).chooseGlobal()
        XCTAssertEqual(urls(both), [c2URL, c1URL, globalURL].map { $0.absoluteString })
        let net = Network([c1URL: .ok(20), c2URL: .ok(10)], regions: [globalWithCores(edges: [], sjc: .degraded, ams: .unavailable)])
        let one = await net.chooseGlobal()
        XCTAssertEqual(urls(one), [c1URL, globalURL].map { $0.absoluteString })
        XCTAssertFalse(net.measured.contains(pings[c2URL.absoluteString]!))
        let none = await Network([c1URL: .ok(20)], regions: [globalWithCores(edges: [], sjc: .planned, ams: .unavailable)]).chooseGlobal()
        XCTAssertEqual(none, [ConnectionInfo(url: globalURL, via: .home)])
    }

    func testFallsBackToTheURLWhenNeitherEdgesNorCoresAnswerOrWithoutCores() async {
        let silent = await Network([:], regions: [globalWithCores()]).chooseGlobal()
        XCTAssertEqual(silent, [ConnectionInfo(url: globalURL, via: .home)])
        let old = await Network([homeURL: .ok(1)], regions: [globalWithoutCores()]).chooseGlobal()
        XCTAssertEqual(old, [ConnectionInfo(url: homeURL, via: .home)])
    }

    func testLeavesOutAnExcludedCore() async {
        let net = Network([c1URL: .ok(10), c2URL: .ok(50)], regions: [globalWithCores(edges: [])])
        let list = await net.chooseGlobal(exclude: [c1URL])
        XCTAssertEqual(urls(list), [c2URL, globalURL].map { $0.absoluteString })
    }
}

/// Collects the arguments the engine passed to its endpoint chooser.
/// Two edges in one location (nrt1 = e1, nrt2 = e2), as several edges of a pop are listed.
private func oneLocation() -> RegionInfo {
    let base = region()
    return RegionInfo(
        id: "sjc", name: base.name, status: .available, pingUrl: base.pingUrl, moderationMode: .local,
        moderationProcessedIn: nil, rtcUrl: base.rtcUrl,
        edges: [
            EdgeInfo(id: "nrt1", name: "nrt1", rtcUrl: listed(e1URL), pingUrl: pings[e1URL.absoluteString]!, pop: "nrt"),
            EdgeInfo(id: "nrt2", name: "nrt2", rtcUrl: listed(e2URL), pingUrl: pings[e2URL.absoluteString]!, pop: "nrt"),
        ])
}

final class EdgePlacementChooserTests: XCTestCase {
    func testTheParticipantsOfARoomMeetOnOneEdgeOfALocation() async {
        let net = Network([e1URL: .ok(30), e2URL: .ok(10)], regions: [oneLocation()])
        func choose(_ room: String) async -> [String] {
            urls(await net.chooser.choose(region: "sjc", homeURL: homeURL, apiUrl: purpleumeDefaultAPIURL, room: room))
        }
        // No room: by score. "lobby" weighs more on nrt1, "会議室" on nrt2 (edge_placement_vectors.json).
        let byScore = await choose("")
        XCTAssertEqual(byScore, [e2URL, e1URL, homeURL].map { $0.absoluteString })
        let lobby = await choose("lobby")
        XCTAssertEqual(lobby, [e1URL, e2URL, homeURL].map { $0.absoluteString })
        let other = await choose("会議室")
        XCTAssertEqual(other, [e2URL, e1URL, homeURL].map { $0.absoluteString })
        // The measurements are remembered for the region; the order is made for each room.
        XCTAssertEqual(net.measured.count, 2)
        XCTAssertEqual(net.listedCount, 1)
    }

    func testEdgesWithoutALocationAreOrderedByScoreWhateverTheRoom() async {
        let net = Network([e1URL: .ok(30), e2URL: .ok(10)])
        let list = await net.chooser.choose(region: "sjc", homeURL: homeURL, apiUrl: purpleumeDefaultAPIURL, room: "lobby")
        XCTAssertEqual(urls(list), [e2URL, e1URL, homeURL].map { $0.absoluteString })
    }
}

private final class ChooserCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _excludes: [[URL]] = []

    var excludes: [[URL]] { lock.lock(); defer { lock.unlock() }; return _excludes }

    func record(_ exclude: [URL]) {
        lock.lock()
        _excludes.append(exclude)
        lock.unlock()
    }
}

final class EdgeEngineTests: EngineTestCase {
    private func makeEdgeEngine(options: EngineOptions = EngineOptions(), chooser: EndpointChooser?) throws {
        let server = self.server!
        let peers = self.peers!
        let deps = EngineDependencies(
            makeTransport: { server.makeTransport() },
            makePeer: { peers.make($0) },
            scheduler: clock,
            logger: logs.logger(.silent),
            chooseEndpoints: chooser)
        engine = try RoomEngine(token: token, options: options, dependencies: deps)
        events = EventLog(engine.events)
    }

    func testConnectsToTheChosenEdgeAndReportsIt() async throws {
        let calls = ChooserCalls()
        try makeEdgeEngine(chooser: { region, home, api, exclude, room in
            calls.record(exclude)
            XCTAssertEqual(region, "sjc")
            XCTAssertEqual(room, "standup")
            XCTAssertEqual(home.absoluteString, homeURL.absoluteString)
            XCTAssertEqual(api, purpleumeDefaultAPIURL)
            return [ConnectionInfo(url: e1URL, via: .edge, edgeId: "sjc-e1", rttMs: 20), ConnectionInfo(url: homeURL, via: .home)]
        })
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await completeJoin(0)
        _ = try await outcome.value()
        XCTAssertEqual(t.url?.absoluteString, e1URL.absoluteString)
        let info = await engine.connectionInfo
        XCTAssertEqual(info, ConnectionInfo(url: e1URL, via: .edge, edgeId: "sjc-e1", rttMs: 20))
        XCTAssertEqual(calls.excludes, [[]])
        guard case .session(let session)? = events.events.first(where: { if case .session = $0 { return true } else { return false } }) else {
            XCTFail("no session event")
            return
        }
        XCTAssertEqual(session.connection.edgeId, "sjc-e1")
    }

    func testEdgeOffConnectsToTheHomeWithoutChoosing() async throws {
        let calls = ChooserCalls()
        let chooser: EndpointChooser = { _, _, _, exclude, _ in
            calls.record(exclude)
            return [ConnectionInfo(url: e1URL, via: .edge, edgeId: "sjc-e1")]
        }
        try makeEdgeEngine(options: EngineOptions(edge: .off), chooser: chooser)
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await completeJoin(0)
        _ = try await outcome.value()
        XCTAssertEqual(t.url?.absoluteString, homeURL.absoluteString)
        let info = await engine.connectionInfo
        XCTAssertEqual(info.via, .home)
        XCTAssertTrue(calls.excludes.isEmpty)
    }

    func testOnAnEdgeADropIsResumedOnTheSameEdgeWithoutChoosingAgain() async throws {
        let calls = ChooserCalls()
        try makeEdgeEngine(chooser: { _, _, _, exclude, _ in
            calls.record(exclude)
            return [ConnectionInfo(url: e1URL, via: .edge, edgeId: "sjc-e1", rttMs: 20), ConnectionInfo(url: c2URL, via: .core, rttMs: 30, coreId: "ams")]
        })
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await completeJoin(0)
        _ = try await outcome.value()
        clock.setRandom(0.5)
        t.serverClose(1006)
        await events.wait("reconnecting(1,150)")
        await clock.fireWhenPending(.reconnectDelay)
        guard let t2 = await server.transport(1) else { throw TestTimeout() }
        await waitUntil("resuming join") { !t2.sent("join").isEmpty }
        XCTAssertEqual(t2.url?.absoluteString, e1URL.absoluteString)
        XCTAssertNotNil(t2.sent("join")[0]["resume"])
        XCTAssertEqual(calls.excludes, [[]])
    }

    func testOnACoreADropChoosesAgainWithoutItAndJoinsAsANewSession() async throws {
        let calls = ChooserCalls()
        try makeEdgeEngine(chooser: { _, _, _, exclude, _ in
            calls.record(exclude)
            if exclude.isEmpty {
                return [ConnectionInfo(url: c2URL, via: .core, rttMs: 20, coreId: "ams"), ConnectionInfo(url: globalURL, via: .home)]
            }
            // The edges answer again.
            return [ConnectionInfo(url: e2URL, via: .edge, edgeId: "sjc-e2", rttMs: 30), ConnectionInfo(url: globalURL, via: .home)]
        })
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await completeJoin(0)
        _ = try await outcome.value()
        let before = await engine.connectionInfo
        XCTAssertEqual(before.via, .core)
        clock.setRandom(0.5)
        t.serverClose(1006)
        await events.wait("reconnecting(1,")
        await clock.fireWhenPending(.reconnectDelay)
        guard let t2 = await server.transport(1) else { throw TestTimeout() }
        await waitUntil("fresh join") { !t2.sent("join").isEmpty }
        XCTAssertEqual(t2.url?.absoluteString, e2URL.absoluteString)
        XCTAssertNil(t2.sent("join")[0]["resume"])
        XCTAssertEqual(calls.excludes.map { $0.map { $0.absoluteString } }, [[], [c2URL.absoluteString]])
        let after = await engine.connectionInfo
        XCTAssertEqual(after, ConnectionInfo(url: e2URL, via: .edge, edgeId: "sjc-e2", rttMs: 30))
    }

    func testAnEmptyChoiceMeansTheHome() async throws {
        try makeEdgeEngine(chooser: { _, _, _, _, _ in [] })
        let engine = self.engine!
        let outcome = Outcome { try await engine.connect() }
        let t = try await completeJoin(0)
        _ = try await outcome.value()
        XCTAssertEqual(t.url?.absoluteString, homeURL.absoluteString)
    }
}

// MARK: - the join carries the token

final class EdgeListSchemeTests: XCTestCase {
    func testAPlainNodeInTheRegionListIsNotUsedUnlessTheListCameOverPlainHTTP() async {
        let base = region()
        let listedRegion = RegionInfo(
            id: "sjc", name: base.name, status: .available, pingUrl: base.pingUrl, moderationMode: .local,
            moderationProcessedIn: nil, rtcUrl: "http://sjc.rtc.purpleume.com/rtc",
            edges: base.edges + [EdgeInfo(id: "sjc-e3", name: "Edge 3", rtcUrl: "ws://sjc-e3.rtc.purpleume.com/rtc", pingUrl: "https://sjc-e3.rtc.purpleume.com/ping")])
        func chooser() -> EdgeChooser {
            EdgeChooser(fetchRegions: { _ in [listedRegion] }, measureNode: { _, _, _ in (10, nil) }, nowMs: { 0 })
        }

        let secure = urls(await chooser().choose(region: "sjc", homeURL: homeURL, apiUrl: purpleumeDefaultAPIURL))
        XCTAssertFalse(secure.contains { $0.hasPrefix("ws://") }, "\(secure)")
        XCTAssertEqual(secure.last, homeURL.absoluteString, "the plain home falls back to the token's region")
        XCTAssertTrue(secure.contains(e1URL.absoluteString))

        // A region list from a local development server over plain HTTP may name plain nodes.
        let dev = urls(await chooser().choose(region: "sjc", homeURL: homeURL, apiUrl: "http://localhost:8080"))
        XCTAssertTrue(dev.contains("ws://sjc-e3.rtc.purpleume.com/rtc?v=1"), "\(dev)")
        XCTAssertEqual(dev.last, "ws://sjc.rtc.purpleume.com/rtc?v=1")
    }
}
