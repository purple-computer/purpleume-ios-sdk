import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Standalone helpers: region list and HTTP round-trip measurement. Usable without a Room.

/// Default REST API base URL.
public let purpleumeDefaultAPIURL = "https://api.purpleume.com"

/// A region rooms can live in, from `listRegions()`.
public struct RegionInfo: Equatable, Sendable {
    public enum Status: String, Sendable {
        case available
        case degraded
        case unavailable
        /// Cannot be connected to yet.
        case planned
    }

    public enum ModerationMode: String, Sendable {
        /// Analysed in this region.
        case local
        /// Analysed in `processedIn`.
        case remote
        /// Not offered.
        case none
    }

    public let id: RegionId
    /// Display name, e.g. `"Global"`.
    public let name: String
    public let status: Status
    /// Endpoint for `measureRtt`.
    public let pingUrl: String
    /// Where video moderation runs for rooms in this region.
    public let moderationMode: ModerationMode
    /// Region that analyses frames when `moderationMode` is `remote`.
    public let moderationProcessedIn: RegionId?
    /// Signaling URL of the region's home, when listed.
    public let rtcUrl: String?
    /// Edge media nodes of the region that can be used now (see `ConnectOptions.edge`). Users
    /// normally connect through one.
    public let edges: [EdgeInfo]
    /// Cores of the region (`global`: Fremont and Amsterdam), with their status. Not for normal
    /// use: the SDK connects to a core directly only when no edge can be used. Measure them with
    /// `measureRtt` to show them next to the edges. Empty when the server lists none.
    public let cores: [RegionCore]

    public init(
        id: RegionId,
        name: String,
        status: Status,
        pingUrl: String,
        moderationMode: ModerationMode,
        moderationProcessedIn: RegionId?,
        rtcUrl: String? = nil,
        edges: [EdgeInfo] = [],
        cores: [RegionCore] = []
    ) {
        self.id = id
        self.name = name
        self.status = status
        self.pingUrl = pingUrl
        self.moderationMode = moderationMode
        self.moderationProcessedIn = moderationProcessedIn
        self.rtcUrl = rtcUrl
        self.edges = edges
        self.cores = cores
    }
}

/// A core of a region (see `ConnectOptions.edge`): a site where rooms live (Fremont, Amsterdam).
/// Users normally connect through an edge; a core takes users directly only as a cover when no
/// edge can be used.
public struct RegionCore: Equatable, Sendable {
    /// Stable id of the core, e.g. `"sjc"`.
    public let id: String
    /// Display name, e.g. `"Fremont"`.
    public let name: String
    /// `available` and `degraded` cores can take users; the others cannot.
    public let status: RegionInfo.Status
    /// Signaling URL of the core.
    public let rtcUrl: String
    /// Endpoint for `measureRtt`.
    public let pingUrl: String

    public init(id: String, name: String, status: RegionInfo.Status, rtcUrl: String, pingUrl: String) {
        self.id = id
        self.name = name
        self.status = status
        self.rtcUrl = rtcUrl
        self.pingUrl = pingUrl
    }
}

/// An edge media node of a region (see `ConnectOptions.edge`). Edges accept the region's
/// tokens and speak the same protocol as its home.
public struct EdgeInfo: Equatable, Sendable {
    /// Stable id of the edge, e.g. `"sjc-e1"`.
    public let id: String
    /// Display name.
    public let name: String
    /// Signaling URL of the edge.
    public let rtcUrl: String
    /// Endpoint for `measureRtt`.
    public let pingUrl: String
    /// Location of the edge, e.g. `"nrt"`, when the server lists one. Several edges may share a
    /// location; the participants of one room are placed on the same edge of a location.
    /// `nil` (older servers): the edge is a location of its own.
    public let pop: String?

    public init(id: String, name: String, rtcUrl: String, pingUrl: String, pop: String? = nil) {
        self.id = id
        self.name = name
        self.rtcUrl = rtcUrl
        self.pingUrl = pingUrl
        self.pop = (pop?.isEmpty ?? true) ? nil : pop
    }
}

/// Result of `measureRtt`.
public struct RttResult: Equatable, Sendable {
    /// The region measured, when one was given.
    public let region: RegionId?
    /// Median round-trip time of the successful samples.
    public let rttMs: Double
    /// Fastest successful sample: the best estimate of the network path itself.
    public let minMs: Double
    /// Spread of the successful samples: their interquartile range.
    public let jitterMs: Double
    /// Each successful sample, in order.
    public let samples: [Double]
}

/// What to measure: a region id (resolved through `listRegions`) or a ping URL from `RegionInfo`.
public enum RttTarget: Sendable {
    case region(RegionId)
    case pingUrl(String)
}

/// One HTTP GET as the RTT helpers need it.
public struct HTTPResult: Sendable {
    public let status: Int
    /// Header fields with lowercased names.
    public let headers: [String: String]
    public let body: Data
    /// Wall-clock duration of the request, ms.
    public let wallMs: Double
    /// Time from sending the request to the first response byte, ms, when the stack reports it.
    public let networkMs: Double?

    public init(status: Int, headers: [String: String], body: Data, wallMs: Double, networkMs: Double?) {
        self.status = status
        self.headers = headers
        self.body = body
        self.wallMs = wallMs
        self.networkMs = networkMs
    }
}

/// HTTP access for the RTT helpers. Throws `PurpleumeError` with `timeout`, `aborted` or
/// `connectionFailed`.
public protocol HTTPFetcher: Sendable {
    func get(url: URL, timeoutMs: Int) async throws -> HTTPResult
}

/// Options for `listRegions`.
public struct ListRegionsOptions: Sendable {
    /// REST API base URL. Default `https://api.purpleume.com`.
    public var apiUrl: String
    /// HTTP stack; the default uses `URLSession`.
    public var fetcher: HTTPFetcher?

    public init(apiUrl: String = purpleumeDefaultAPIURL, fetcher: HTTPFetcher? = nil) {
        self.apiUrl = apiUrl
        self.fetcher = fetcher
    }
}

/// Options for `measureRtt`.
public struct MeasureRttOptions: Sendable {
    /// Number of round trips to time, after one warm-up. Default 5.
    public var samples: Int
    /// Give up on a single round trip after this long. Default 3000.
    public var timeoutMs: Int
    /// REST API base URL used to resolve a region id.
    public var apiUrl: String
    /// HTTP stack; the default uses `URLSession`.
    public var fetcher: HTTPFetcher?

    public init(samples: Int = 5, timeoutMs: Int = 3000, apiUrl: String = purpleumeDefaultAPIURL, fetcher: HTTPFetcher? = nil) {
        self.samples = samples
        self.timeoutMs = timeoutMs
        self.apiUrl = apiUrl
        self.fetcher = fetcher
    }
}

public enum RttMath {
    static func round2(_ n: Double) -> Double { (n * 100).rounded() / 100 }

    static func quantile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let pos = Double(sorted.count - 1) * q
        let lo = Int(pos.rounded(.down))
        let hi = Int(pos.rounded(.up))
        let a = sorted[lo]
        let b = sorted[min(hi, sorted.count - 1)]
        return a + (b - a) * (pos - Double(lo))
    }

    /// Median, minimum and jitter (interquartile range) of a set of samples. The median resists
    /// the occasional slow sample; the minimum is the best estimate of the path itself.
    public static func summarize(_ samples: [Double]) -> (rttMs: Double, minMs: Double, jitterMs: Double) {
        guard !samples.isEmpty else { return (0, 0, 0) }
        let sorted = samples.sorted()
        return (
            round2(quantile(sorted, 0.5)),
            round2(sorted[0]),
            round2(quantile(sorted, 0.75) - quantile(sorted, 0.25))
        )
    }

    private static let durPattern = try! NSRegularExpression(
        pattern: ";\\s*dur\\s*=\\s*\"?([0-9]*\\.?[0-9]+)\"?", options: [.caseInsensitive])

    /// Metrics of a `Server-Timing` header that are not time spent on the request.
    /// `load` carries the node's load in percent (`load;dur=37`).
    private static let notTime: Set<String> = ["load"]

    private static func metricName(_ metric: String) -> String {
        let name = metric.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return name.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func dur(_ metric: String) -> Double? {
        let range = NSRange(metric.startIndex..<metric.endIndex, in: metric)
        guard let m = durPattern.firstMatch(in: metric, options: [], range: range),
              let r = Range(m.range(at: 1), in: metric) else { return nil }
        return Double(metric[r])
    }

    /// Sum of the `dur` values of a `Server-Timing` header (`app;dur=0.4, db;dur=1`), without
    /// `load`: only time the server spent on the request is subtracted from a round trip.
    public static func parseServerTiming(_ header: String?) -> Double {
        guard let header = header, !header.isEmpty else { return 0 }
        var total = 0.0
        for metric in header.split(separator: ",") {
            let s = String(metric)
            if notTime.contains(metricName(s)) { continue }
            guard let v = dur(s) else { continue }
            total += v
        }
        return total.isFinite ? total : 0
    }

    /// The node load in percent (0-100) from `Server-Timing: load;dur=<n>`, or `nil`.
    public static func parseServerLoad(_ header: String?) -> Double? {
        guard let header = header, !header.isEmpty else { return nil }
        for metric in header.split(separator: ",") {
            let s = String(metric)
            guard metricName(s) == "load", let v = dur(s), v.isFinite else { continue }
            return min(100, max(0, v))
        }
        return nil
    }

    /// One round trip in ms with the server's own processing time removed. Never negative.
    public static func roundTrip(of result: HTTPResult) -> Double {
        let serverMs = parseServerTiming(result.headers["server-timing"])
        if let net = result.networkMs, net > 0 { return max(0, net - serverMs) }
        return max(0, result.wallMs - serverMs)
    }
}

/// `HTTPFetcher` over `URLSession`.
public final class URLSessionHTTPFetcher: NSObject, HTTPFetcher, @unchecked Sendable {
    private let session: URLSession

    public override init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config)
        super.init()
    }

    private final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double?

        var networkMs: Double? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let t = metrics.transactionMetrics.last,
                  let start = t.requestStartDate, let end = t.responseStartDate else { return }
            lock.lock()
            value = end.timeIntervalSince(start) * 1000
            lock.unlock()
        }
    }

    public func get(url: URL, timeoutMs: Int) async throws -> HTTPResult {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = Double(max(1, timeoutMs)) / 1000
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let collector = MetricsCollector()
        let t0 = Date()
        do {
            let (data, response) = try await session.data(for: request, delegate: collector)
            let wall = Date().timeIntervalSince(t0) * 1000
            guard let http = response as? HTTPURLResponse else {
                throw PurpleumeError(.connectionFailed, "the response is not HTTP")
            }
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                if let ks = k as? String, let vs = v as? String { headers[ks.lowercased()] = vs }
            }
            return HTTPResult(status: http.statusCode, headers: headers, body: data, wallMs: wall, networkMs: collector.networkMs)
        } catch let e as PurpleumeError {
            throw e
        } catch is CancellationError {
            throw PurpleumeError(.aborted, "the request was aborted")
        } catch let e as URLError where e.code == .cancelled {
            throw PurpleumeError(.aborted, "the request was aborted")
        } catch let e as URLError where e.code == .timedOut {
            throw PurpleumeError(.timeout, "no response within \(timeoutMs) ms")
        } catch {
            throw PurpleumeError(.connectionFailed, "the request failed", cause: error)
        }
    }
}

private func parseRegion(_ raw: Any) -> RegionInfo? {
    guard let r = raw as? [String: Any], let id = r["id"] as? String, let pingUrl = r["pingUrl"] as? String else { return nil }
    let mod = r["moderation"] as? [String: Any] ?? [:]
    let modeRaw = mod["mode"] as? String ?? ""
    let mode: RegionInfo.ModerationMode = (modeRaw == "local" || modeRaw == "remote") ? RegionInfo.ModerationMode(rawValue: modeRaw)! : .none
    let statusRaw = r["status"] as? String ?? ""
    // An unknown status is safest read as "cannot be used".
    let status: RegionInfo.Status = (statusRaw == "available" || statusRaw == "degraded" || statusRaw == "planned")
        ? RegionInfo.Status(rawValue: statusRaw)! : .unavailable
    let rtcUrl = r["rtcUrl"] as? String
    return RegionInfo(
        id: id,
        name: r["name"] as? String ?? id,
        status: status,
        pingUrl: pingUrl,
        moderationMode: mode,
        moderationProcessedIn: mod["processedIn"] as? String,
        rtcUrl: (rtcUrl?.isEmpty ?? true) ? nil : rtcUrl,
        edges: (r["edges"] as? [Any] ?? []).compactMap { parseEdge($0) },
        // Older servers list no cores.
        cores: (r["cores"] as? [Any] ?? []).compactMap { parseCore($0) })
}

private func parseCore(_ raw: Any) -> RegionCore? {
    guard let c = raw as? [String: Any],
          let id = c["id"] as? String, !id.isEmpty,
          let rtcUrl = c["rtcUrl"] as? String, !rtcUrl.isEmpty,
          let pingUrl = c["pingUrl"] as? String, !pingUrl.isEmpty else { return nil }
    // As for edges, no status means available; as for regions, an unknown one means "cannot be used".
    let raw = c["status"]
    let status: RegionInfo.Status
    if raw == nil || raw is NSNull {
        status = .available
    } else if let s = raw as? String, s == "available" || s == "degraded" || s == "planned" {
        status = RegionInfo.Status(rawValue: s)!
    } else {
        status = .unavailable
    }
    return RegionCore(id: id, name: c["name"] as? String ?? id, status: status, rtcUrl: rtcUrl, pingUrl: pingUrl)
}

private func parseEdge(_ raw: Any) -> EdgeInfo? {
    guard let e = raw as? [String: Any],
          let id = e["id"] as? String, !id.isEmpty,
          let rtcUrl = e["rtcUrl"] as? String, !rtcUrl.isEmpty,
          let pingUrl = e["pingUrl"] as? String, !pingUrl.isEmpty else { return nil }
    // The server lists available edges only; anything else it may add later is not usable.
    if let status = e["status"], !(status is NSNull), (status as? String) != "available" { return nil }
    // Older servers send no pop: the edge is then a location of its own.
    return EdgeInfo(id: id, name: e["name"] as? String ?? id, rtcUrl: rtcUrl, pingUrl: pingUrl, pop: e["pop"] as? String)
}

private func trimTrailingSlashes(_ s: String) -> String {
    var out = s
    while out.hasSuffix("/") { out.removeLast() }
    return out
}

/// List purpleUMe regions (`GET {apiUrl}/v1/regions`). Needs no token or API key.
/// - Throws: `PurpleumeError` `connectionFailed`, `rateLimited`, `timeout`, `aborted`.
public func listRegions(options: ListRegionsOptions = ListRegionsOptions()) async throws -> [RegionInfo] {
    let fetcher = options.fetcher ?? URLSessionHTTPFetcher()
    guard let url = URL(string: trimTrailingSlashes(options.apiUrl) + "/v1/regions") else {
        throw PurpleumeError(.invalidRequest, "apiUrl is not a valid URL")
    }
    let res = try await fetcher.get(url: url, timeoutMs: 10_000)
    if res.status == 429 {
        let after = Double(res.headers["retry-after"] ?? "") ?? 0
        throw PurpleumeError(.rateLimited, "too many requests", retryAfterMs: after > 0 ? Int(after * 1000) : nil)
    }
    guard (200...299).contains(res.status) else {
        throw PurpleumeError(.connectionFailed, "the region list could not be loaded (HTTP \(res.status))")
    }
    guard let body = try? JSONSerialization.jsonObject(with: res.body, options: []) else {
        throw PurpleumeError(.connectionFailed, "the region list is not valid JSON")
    }
    guard let data = (body as? [String: Any])?["data"] as? [Any] else {
        throw PurpleumeError(.connectionFailed, "the region list has an unexpected shape")
    }
    return data.compactMap { parseRegion($0) }
}

private func pingURL(_ pingUrl: String, _ n: Int) -> URL? {
    // A unique URL per request defeats caches.
    let nonce = String(Int(Date().timeIntervalSince1970 * 1000), radix: 36) + String(n) + String(Int.random(in: 0..<1_000_000), radix: 36)
    return URL(string: pingUrl + (pingUrl.contains("?") ? "&" : "?") + "_=" + nonce)
}

/// One timed round trip, in ms, with the server's own processing time removed, and the load it reported.
private func pingOnce(_ fetcher: HTTPFetcher, _ pingUrl: String, _ n: Int, _ timeoutMs: Int) async throws -> (ms: Double, loadPct: Double?) {
    guard let url = pingURL(pingUrl, n) else { throw PurpleumeError(.invalidRequest, "pingUrl is not a valid URL") }
    let res = try await fetcher.get(url: url, timeoutMs: timeoutMs)
    guard (200...299).contains(res.status) else {
        throw PurpleumeError(.connectionFailed, "ping failed (HTTP \(res.status))")
    }
    return (RttMath.roundTrip(of: res), RttMath.parseServerLoad(res.headers["server-timing"]))
}

/// Measure round-trip time to a region over HTTP: one warm-up request that pays for DNS, TCP
/// and TLS, then `samples` requests on the kept-alive connection. Needs no token and is not billed.
/// - Throws: `PurpleumeError` `regionUnknown`, `connectionFailed` (no sample succeeded),
///   `timeout`, `aborted`.
public func measureRtt(_ target: RttTarget, options: MeasureRttOptions = MeasureRttOptions()) async throws -> RttResult {
    try await measureRttWithLoad(target, options: options).result
}

/// `measureRtt` plus the load the node last reported (`Server-Timing: load;dur=<percent>`), for
/// choosing among a region's edges and cores.
func measureRttWithLoad(_ target: RttTarget, options: MeasureRttOptions) async throws -> (result: RttResult, loadPct: Double?) {
    let wanted = min(50, max(1, options.samples))
    let timeoutMs = options.timeoutMs > 0 ? options.timeoutMs : 3000
    // One fetcher for the whole measurement so that the samples share a connection.
    let fetcher = options.fetcher ?? URLSessionHTTPFetcher()
    if Task.isCancelled { throw PurpleumeError(.aborted, "the measurement was aborted") }

    let pingUrl: String
    var region: RegionId?
    switch target {
    case .region(let id):
        guard Token.isRegionId(id) else { throw PurpleumeError(.regionUnknown, "\"\(id)\" is not a region id") }
        let regions = try await listRegions(options: ListRegionsOptions(apiUrl: options.apiUrl, fetcher: fetcher))
        guard let found = regions.first(where: { $0.id == id }) else {
            throw PurpleumeError(.regionUnknown, "region \"\(id)\" does not exist")
        }
        pingUrl = found.pingUrl
        region = found.id
    case .pingUrl(let url):
        guard !url.isEmpty else { throw PurpleumeError(.invalidRequest, "measureRtt needs a region id or a ping URL") }
        pingUrl = url
    }

    var failure: PurpleumeError?
    var allTimeouts = true
    func note(_ e: Error) throws {
        let pe = PurpleumeError.wrap(e, fallback: .connectionFailed, message: "ping failed")
        if pe.code == .aborted { throw pe }
        if pe.code != .timeout { allTimeouts = false }
        failure = pe
    }

    var warm = true
    var load: Double?
    do {
        load = try await pingOnce(fetcher, pingUrl, 0, timeoutMs).loadPct
    } catch {
        try note(error)
        warm = false
    }
    var samples: [Double] = []
    for i in 1...wanted {
        do {
            let p = try await pingOnce(fetcher, pingUrl, i, timeoutMs)
            if let l = p.loadPct { load = l }
            samples.append(RttMath.round2(p.ms))
        } catch {
            try note(error)
            // Unreachable from the start: do not make the caller sit through every timeout.
            if !warm && samples.isEmpty { break }
        }
    }
    if samples.isEmpty {
        if failure != nil && allTimeouts { throw PurpleumeError(.timeout, "no ping was answered in time") }
        throw PurpleumeError(.connectionFailed, "no ping succeeded")
    }
    let summary = RttMath.summarize(samples)
    let result = RttResult(region: region, rttMs: summary.rttMs, minMs: summary.minMs, jitterMs: summary.jitterMs, samples: samples)
    return (result, load)
}
