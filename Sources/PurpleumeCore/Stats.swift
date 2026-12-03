import Foundation

/// One value of a WebRTC stats entry.
public enum StatValue: Equatable, Sendable {
    case number(Double)
    case string(String)

    var number: Double? {
        if case .number(let n) = self, n.isFinite { return n }
        return nil
    }

    var string: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// Booleans arrive as numbers (`NSNumber`) from the native stack.
    var isTrue: Bool {
        if case .number(let n) = self { return n != 0 }
        if case .string(let s) = self { return s == "true" }
        return false
    }
}

/// One entry of an `RTCStatsReport` (`RTCStatistics` in the Objective-C API).
public struct StatEntry: Equatable, Sendable {
    public let id: String
    public let type: String
    public let values: [String: StatValue]

    public init(id: String, type: String, values: [String: StatValue]) {
        self.id = id
        self.type = type
        self.values = values
    }
}

/// Counters kept between two `stats()` calls to turn totals into rates.
public struct StatsSample: Equatable, Sendable {
    public var timestamp: Double = 0
    public var bytesSent: Double = 0
    public var bytesReceived: Double = 0
    public var packetsSent: Double = 0
    public var packetsReceived: Double = 0
    /// Packets lost on the way in (our own receivers).
    public var lostInbound: Double = 0
    /// Packets the server reported lost of what we sent.
    public var lostOutbound: Double = 0

    public init() {}
}

public enum StatsMath {
    private static func selectedPair(_ all: [StatEntry]) -> StatEntry? {
        var byId: [String: StatEntry] = [:]
        for s in all { byId[s.id] = s }
        for s in all where s.type == "transport" {
            if let pairId = s.values["selectedCandidatePairId"]?.string, let pair = byId[pairId] {
                return pair
            }
        }
        let pairs = all.filter { $0.type == "candidate-pair" }
        if let p = pairs.first(where: { $0.values["selected"]?.isTrue == true }) { return p }
        return pairs.first(where: { $0.values["nominated"]?.isTrue == true && $0.values["state"]?.string == "succeeded" })
    }

    private static func connectionType(_ all: [StatEntry], _ pair: StatEntry?) -> ConnectionType? {
        guard let pair = pair, let localId = pair.values["localCandidateId"]?.string,
              let local = all.first(where: { $0.id == localId }) else { return nil }
        if local.values["candidateType"]?.string == "relay" { return .relay }
        let proto = local.values["protocol"]?.string?.lowercased() ?? ""
        return proto == "tcp" ? .tcp : .udp
    }

    /// Normalise a stats report.
    ///
    /// Bitrates and the receive-side loss are differences against `previous`, so the first call
    /// reports `0` / `nil` for them.
    public static func normalize(_ all: [StatEntry], previous: StatsSample?, nowMs: Double) -> (stats: RoomStats, sample: StatsSample) {
        let pair = selectedPair(all)
        var sample = StatsSample()
        sample.timestamp = nowMs
        var remoteRtt: Double?
        var fractionLost: Double?
        for s in all {
            switch s.type {
            case "outbound-rtp":
                sample.bytesSent += s.values["bytesSent"]?.number ?? 0
                sample.packetsSent += s.values["packetsSent"]?.number ?? 0
            case "inbound-rtp":
                sample.bytesReceived += s.values["bytesReceived"]?.number ?? 0
                sample.packetsReceived += s.values["packetsReceived"]?.number ?? 0
                sample.lostInbound += max(0, s.values["packetsLost"]?.number ?? 0)
            case "remote-inbound-rtp":
                sample.lostOutbound += max(0, s.values["packetsLost"]?.number ?? 0)
                if let rtt = s.values["roundTripTime"]?.number { remoteRtt = max(remoteRtt ?? 0, rtt) }
                if let fl = s.values["fractionLost"]?.number { fractionLost = max(fractionLost ?? 0, fl) }
            default:
                break
            }
        }

        let pairRtt = pair?.values["currentRoundTripTime"]?.number
        let rttSeconds = pairRtt ?? remoteRtt

        var bitrateUp = 0
        var bitrateDown = 0
        var lossIn: Double?
        var lossOut: Double? = fractionLost
        if let previous = previous {
            let dt = nowMs - previous.timestamp
            if dt > 0 {
                bitrateUp = max(0, Int(((sample.bytesSent - previous.bytesSent) * 8000 / dt).rounded()))
                bitrateDown = max(0, Int(((sample.bytesReceived - previous.bytesReceived) * 8000 / dt).rounded()))
                let lost = sample.lostInbound - previous.lostInbound
                let received = sample.packetsReceived - previous.packetsReceived
                if lost >= 0, received >= 0, lost + received > 0 { lossIn = lost / (lost + received) }
                if lossOut == nil {
                    let lostOut = sample.lostOutbound - previous.lostOutbound
                    let sent = sample.packetsSent - previous.packetsSent
                    if lostOut >= 0, sent > 0 { lossOut = min(1, lostOut / sent) }
                }
            }
        }
        let packetLoss: Double? = (lossIn == nil && lossOut == nil) ? nil : min(1, max(lossIn ?? 0, lossOut ?? 0))
        let rttMs: Double? = rttSeconds.map { ($0 * 1000 * 10).rounded() / 10 }

        let stats = RoomStats(
            rttMs: rttMs,
            packetLoss: packetLoss,
            bitrateUp: bitrateUp,
            bitrateDown: bitrateDown,
            connectionType: connectionType(all, pair),
            timestamp: nowMs)
        return (stats, sample)
    }

    /// Coarse quality from a stats summary. `lost` is decided from the ICE state, not here.
    public static func quality(of stats: RoomStats) -> ConnectionQuality {
        let rtt = stats.rttMs ?? 0
        let loss = stats.packetLoss ?? 0
        if rtt > 400 || loss > 0.05 { return .poor }
        if rtt > 150 || loss > 0.01 { return .good }
        return .excellent
    }
}
