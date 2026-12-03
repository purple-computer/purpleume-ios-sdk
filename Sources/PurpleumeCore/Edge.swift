import Foundation

// Choosing where to connect inside a region: one of its edge media nodes normally, one of its
// cores (Fremont, Amsterdam) only as a cover when no edge can be used, and the region's own URL
// as the last resort. Edges and cores accept the same token and speak the same protocol, so the
// choice is only about the network path and how busy each node is.
//
// Nothing here may hold up a connect for long or make it fail: whatever goes wrong (the region
// list, a measurement) ends at the region's URL. Same rules as the Web SDK (sdk/js/src/edge.ts).

/// Whether `Room.connect` chooses among the region's edges and cores (`ConnectOptions.edge`).
public enum EdgeMode: String, Sendable {
    /// Measure the region's edges (and its cores, a cover) and connect to the best edge. The default.
    case auto
    /// Always connect to the region's URL.
    case off
}

/// Where a room is connected (`Room.connectionInfo`).
public struct ConnectionInfo: Equatable, Sendable {
    public enum Via: String, Sendable {
        /// The region's own URL (listed, derived from the token, or `rtcUrl`): the last resort.
        case home
        /// One of the region's edge nodes: the normal case.
        case edge
        /// One of the region's cores, directly: a cover while no edge can be used.
        case core
    }

    /// Signaling URL of the node in use (or last tried while connecting).
    public let url: URL
    public let via: Via
    /// Id of the edge, when `via` is `edge`.
    public let edgeId: String?
    /// Median round-trip time measured to this endpoint when it was chosen, when it was measured.
    public let rttMs: Double?
    /// Id of the core, when `via` is `core`.
    public let coreId: String?

    public init(url: URL, via: Via, edgeId: String? = nil, rttMs: Double? = nil, coreId: String? = nil) {
        self.url = url
        self.via = via
        self.edgeId = edgeId
        self.rttMs = rttMs
        self.coreId = coreId
    }
}

/// One endpoint that answered: its median round-trip time and the load it reported.
public struct EdgeMeasurement: Equatable, Sendable {
    public let endpoint: ConnectionInfo
    public let rttMs: Double
    /// Reported load in percent, when the node sent one.
    public let loadPct: Double?

    public init(endpoint: ConnectionInfo, rttMs: Double, loadPct: Double? = nil) {
        self.endpoint = endpoint
        self.rttMs = rttMs
        self.loadPct = loadPct
    }
}

/// The selection rules, without any I/O.
public enum EdgeSelection {
    /// Total time for the lookup and the measurements, ms.
    public static let budgetMs = 1500
    /// Round trips per endpoint, after one warm-up.
    public static let samples = 3
    /// Score penalty per percent of load, ms.
    public static let loadWeightMs = 0.5
    /// An edge at or above this load is avoided unless no other edge answers.
    public static let overloadedPct = 90.0
    static let regionsTtlMs = 30_000.0
    static let decisionTtlMs = 60_000.0

    static func load(_ m: EdgeMeasurement) -> Double {
        guard let l = m.loadPct, l.isFinite else { return 0 }
        return l
    }

    /// Median RTT plus 0.5 ms per percent of load.
    public static func score(_ m: EdgeMeasurement) -> Double {
        m.rttMs + loadWeightMs * load(m)
    }

    /// Order the endpoints that answered, best first:
    /// 1. the edges, by score (edges at 90 % load or more only when no other edge answered);
    /// 2. the cores, by RTT alone: a cover, first only when no edge answered;
    /// 3. `home` (the region's URL), always, as the last resort.
    /// Measurements of the home itself are ignored: it is never preferred to an edge or a core.
    public static func rank(home: ConnectionInfo, measured: [EdgeMeasurement]) -> [ConnectionInfo] {
        // Equal keys keep the order they were measured in.
        func stable(_ list: [EdgeMeasurement], by key: (EdgeMeasurement) -> Double) -> [EdgeMeasurement] {
            list.enumerated()
                .sorted { a, b in
                    let ka = key(a.element), kb = key(b.element)
                    return ka != kb ? ka < kb : a.offset < b.offset
                }
                .map { $0.element }
        }
        let edges = measured.filter { $0.endpoint.via == .edge }
        let fine = edges.filter { load($0) < overloadedPct }
        let usableEdges = stable(fine.isEmpty ? edges : fine, by: score)
        let cores = stable(measured.filter { $0.endpoint.via == .core }, by: { $0.rttMs })
        var endpoints = (usableEdges + cores).map {
            ConnectionInfo(url: $0.endpoint.url, via: $0.endpoint.via, edgeId: $0.endpoint.edgeId, rttMs: $0.rttMs, coreId: $0.endpoint.coreId)
        }
        endpoints.append(home)
        return endpoints
    }

    /// A listed core that can take users.
    static func coreUsable(_ status: RegionInfo.Status) -> Bool {
        status == .available || status == .degraded
    }

    /// A listed signaling URL in the form the SDK connects to (`wss://.../rtc?v=1`), or `nil`
    /// when unusable.
    static func wsURL(_ s: String?) -> URL? {
        guard let s = s, !s.isEmpty else { return nil }
        return try? Token.overrideURL(s)
    }

    static func sameURL(_ a: URL, _ b: URL) -> Bool {
        (wsURL(a.absoluteString) ?? a) == (wsURL(b.absoluteString) ?? b)
    }
}

/// Picks where to connect in a region, with the region list and the decisions cached.
/// `EdgeChooser.shared` serves every room of the process; tests make their own.
public actor EdgeChooser {
    /// Regions of `GET {apiUrl}/v1/regions`.
    public typealias FetchRegions = @Sendable (_ apiUrl: String) async throws -> [RegionInfo]
    /// Median RTT in ms and the reported load in percent; throws when the node does not answer.
    public typealias MeasureNode = @Sendable (_ pingUrl: String, _ samples: Int, _ timeoutMs: Int) async throws -> (rttMs: Double, loadPct: Double?)

    /// Over the network (`URLSession`).
    public static let shared = EdgeChooser(
        fetchRegions: { api in try await listRegions(options: ListRegionsOptions(apiUrl: api)) },
        measureNode: { ping, samples, timeoutMs in
            let r = try await measureRttWithLoad(.pingUrl(ping), options: MeasureRttOptions(samples: samples, timeoutMs: timeoutMs))
            return (r.result.rttMs, r.loadPct)
        },
        nowMs: { Date().timeIntervalSince1970 * 1000 })

    private let fetchRegions: FetchRegions
    private let measureNode: MeasureNode
    private let nowMs: @Sendable () -> Double
    private var regionsCache: [String: (at: Double, regions: [RegionInfo])] = [:]
    private var decisions: [String: (at: Double, endpoints: [ConnectionInfo])] = [:]

    public init(fetchRegions: @escaping FetchRegions, measureNode: @escaping MeasureNode, nowMs: @escaping @Sendable () -> Double) {
        self.fetchRegions = fetchRegions
        self.measureNode = measureNode
        self.nowMs = nowMs
    }

    /// Forget cached region lists and decisions.
    public func reset() {
        regionsCache = [:]
        decisions = [:]
    }

    private struct Candidate: Sendable {
        let endpoint: ConnectionInfo
        let pingUrl: String
    }

    /// What one round found, filled in as far as the budget allowed.
    private final class Round: @unchecked Sendable {
        private let lock = NSLock()
        var fetched: [RegionInfo]?
        var home: ConnectionInfo?
        var results: [(index: Int, measurement: EdgeMeasurement)] = []

        func sync<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    /// The endpoints to try in `region`, best first (`EdgeSelection.rank`): the edges that
    /// answered, then the cores that answered, then the region's URL, always last. Never fails.
    ///
    /// - Parameters:
    ///   - homeURL: URL of the region derived from the token, used when the region list has none.
    ///   - exclude: Signaling URLs to avoid (a draining node, a lost core).
    public func choose(region: String, homeURL: URL, apiUrl: String, exclude: [URL] = [], budgetMs: Int = EdgeSelection.budgetMs) async -> [ConnectionInfo] {
        var api = apiUrl
        while api.hasSuffix("/") { api.removeLast() }
        let key = api + " " + region
        let fallback = [ConnectionInfo(url: homeURL, via: .home)]
        if exclude.isEmpty, let hit = decisions[key], nowMs() - hit.at < EdgeSelection.decisionTtlMs {
            return hit.endpoints
        }
        let budget = budgetMs > 0 ? budgetMs : EdgeSelection.budgetMs
        var cached: [RegionInfo]?
        if let hit = regionsCache[api], nowMs() - hit.at < EdgeSelection.regionsTtlMs { cached = hit.regions }

        let round = Round()
        let fetch = fetchRegions
        let measure = measureNode
        let known = cached
        let target = api
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await EdgeChooser.run(round, known, fetch, measure, region, homeURL, target, exclude, budget)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budget) * 1_000_000)
            }
            // Whichever ends first: the work, or the budget.
            _ = await group.next()
            group.cancelAll()
        }

        let (fetched, home, results) = round.sync { (round.fetched, round.home, round.results) }
        if let fetched = fetched { regionsCache[api] = (nowMs(), fetched) }
        guard let homeEndpoint = home else { return fallback }
        let ok = results.sorted { $0.index < $1.index }.map { $0.measurement }
        let endpoints = EdgeSelection.rank(home: homeEndpoint, measured: ok)
        // Only a choice of an edge is remembered: a fall-back to a core or to the region's URL is
        // looked at again on the next connect, so that users go back to an edge once one answers.
        if endpoints[0].via == .edge { decisions[key] = (nowMs(), endpoints) }
        return endpoints
    }

    private static func run(
        _ round: Round,
        _ cached: [RegionInfo]?,
        _ fetch: FetchRegions,
        _ measure: @escaping MeasureNode,
        _ region: String,
        _ homeURL: URL,
        _ api: String,
        _ exclude: [URL],
        _ budget: Int
    ) async {
        let regions: [RegionInfo]
        if let cached = cached {
            regions = cached
        } else {
            do {
                regions = try await fetch(api)
            } catch {
                return
            }
            round.sync { round.fetched = regions }
        }
        if Task.isCancelled { return }
        guard let info = regions.first(where: { $0.id == region }) else { return }

        let home = ConnectionInfo(url: EdgeSelection.wsURL(info.rtcUrl) ?? homeURL, via: .home)
        round.sync { round.home = home }
        var seen: [URL] = [home.url]
        func take(_ u: URL) -> Bool {
            if exclude.contains(where: { EdgeSelection.sameURL($0, u) }) || seen.contains(where: { EdgeSelection.sameURL($0, u) }) { return false }
            seen.append(u)
            return true
        }
        var cores: [Candidate] = []
        for c in info.cores where EdgeSelection.coreUsable(c.status) {
            guard let url = EdgeSelection.wsURL(c.rtcUrl), take(url) else { continue }
            cores.append(Candidate(endpoint: ConnectionInfo(url: url, via: .core, coreId: c.id), pingUrl: c.pingUrl))
        }
        var edges: [Candidate] = []
        for e in info.edges {
            guard let url = EdgeSelection.wsURL(e.rtcUrl), take(url) else { continue }
            edges.append(Candidate(endpoint: ConnectionInfo(url: url, via: .edge, edgeId: e.id), pingUrl: e.pingUrl))
        }
        // Nothing to choose between: no need to measure.
        if edges.isEmpty && cores.isEmpty { return }

        // Edges and cores are measured together, so that falling back to a core costs no second
        // round of measurements.
        let list = edges + cores
        await withTaskGroup(of: Void.self) { group in
            for (i, c) in list.enumerated() where !c.pingUrl.isEmpty {
                group.addTask {
                    do {
                        let r = try await measure(c.pingUrl, EdgeSelection.samples, budget)
                        let m = EdgeMeasurement(endpoint: c.endpoint, rttMs: r.rttMs, loadPct: r.loadPct)
                        round.sync { round.results.append((index: i, measurement: m)) }
                    } catch {
                        // A failure excludes the candidate.
                    }
                }
            }
        }
    }
}
