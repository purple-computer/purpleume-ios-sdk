import Foundation

// The engine's view of a WebRTC PeerConnection. PurpleumeCore never imports WebRTC: the real
// implementation lives in PurpleumeRTC/WebRTCAdapter, tests use a scripted fake.

/// Opaque handle of a transceiver, assigned by the adapter. Stable for the life of the PeerConnection.
public typealias TransceiverID = Int

public enum TransceiverDirection: String, Sendable {
    case sendOnly
    case recvOnly
    case inactive
}

public enum IceState: String, Sendable {
    case new
    case checking
    case connected
    case completed
    case failed
    case disconnected
    case closed
}

/// One RTP send encoding (`RTCRtpEncodingParameters`).
public struct SendEncoding: Equatable, Sendable {
    /// `q`, `h`, `f` for simulcast; `nil` for a single encoding.
    public let rid: String?
    public let maxBitrateBps: Int?
    public let scaleResolutionDownBy: Double?

    public init(rid: String?, maxBitrateBps: Int?, scaleResolutionDownBy: Double?) {
        self.rid = rid
        self.maxBitrateBps = maxBitrateBps
        self.scaleResolutionDownBy = scaleResolutionDownBy
    }
}

/// What the PeerConnection reports to the engine.
public enum PeerEvent: Sendable {
    case localCandidate(WireCandidate)
    case iceState(IceState)
}

/// A local track being published. The engine only needs to enable/disable and stop it.
public protocol LocalMediaHandle: AnyObject, Sendable {
    var kind: TrackKind { get }
    /// True when the underlying track has ended and can no longer be published.
    var isEnded: Bool { get }
    /// Stop or resume sending media without unpublishing (mute).
    func setEnabled(_ enabled: Bool)
    /// Stop capturing for good. Only called on tracks the SDK captured itself.
    func stop()
}

/// A remote track bound to a receive transceiver. Opaque to the engine.
public protocol RemoteMediaHandle: AnyObject, Sendable {
    var kind: TrackKind { get }
}

/// One `RTCPeerConnection`, unified plan, max-bundle, rtcp-mux required.
///
/// The client is always the offerer. Media is addressed by transceiver, and a transceiver is
/// mapped to the protocol by its `mid` only.
public protocol PeerConnectionAdapter: AnyObject, Sendable {
    /// Install the event sink. Called once, before any other method.
    func setEventHandler(_ handler: @escaping @Sendable (PeerEvent) -> Void)

    /// Add a `sendonly` transceiver for `track`. `encodings` are fixed at creation (simulcast
    /// cannot be switched on or off later).
    func addSendTransceiver(track: LocalMediaHandle, encodings: [SendEncoding]) throws -> TransceiverID
    /// Add a `recvonly` transceiver.
    func addRecvTransceiver(kind: TrackKind) throws -> TransceiverID
    /// Change the direction. Transceivers are never stopped: a stopped section becomes port 0.
    func setDirection(_ id: TransceiverID, _ direction: TransceiverDirection)
    /// `RTCRtpSender.replaceTrack`. `nil` detaches the track.
    func replaceTrack(_ id: TransceiverID, track: LocalMediaHandle?)
    /// Update `maxBitrate` of the existing encodings, in order. Best effort.
    func setMaxBitrates(_ id: TransceiverID, _ bitrates: [Int?])
    /// The transceiver's mid; `nil` until the first local description that contains it.
    func mid(of id: TransceiverID) -> String?
    /// The receiver's track of a receive transceiver.
    func receiverTrack(of id: TransceiverID) -> RemoteMediaHandle?

    /// True while the signaling state is `have-local-offer`.
    var hasLocalOffer: Bool { get }
    /// True once a remote description has been applied.
    var hasRemoteDescription: Bool { get }
    var iceState: IceState { get }

    /// Create an offer, restarting ICE when asked. Returns the SDP.
    func createOffer(iceRestart: Bool) async throws -> String
    /// `setLocalDescription({type: "offer", sdp})`.
    func setLocalOffer(_ sdp: String) async throws
    /// `setLocalDescription({type: "rollback"})`.
    func rollback() async throws
    /// `setRemoteDescription({type: "answer", sdp})`.
    func setRemoteAnswer(_ sdp: String) async throws
    func addIceCandidate(_ candidate: WireCandidate) async throws
    /// `setConfiguration` with a replacement ICE server list. Returns false when it was refused.
    func setIceServers(_ servers: [WireIceServer]) -> Bool
    func stats() async throws -> [StatEntry]
    func close()
}

/// Bitrate defaults and simulcast layout (protocol sections 4.10 and 7).
public enum MediaMath {
    /// Default send cap for a camera of the given capture size, bits per second.
    public static func cameraBitrate(width: Int, height: Int) -> Int {
        let pixels = width * height
        if pixels >= 3840 * 2160 { return 8_000_000 }
        if pixels >= 1920 * 1080 { return 2_500_000 }
        if pixels >= 1280 * 720 { return 1_500_000 }
        if pixels >= 640 * 360 { return 800_000 }
        return 400_000
    }

    /// Default send cap for a screen share of the given size, bits per second.
    public static func screenBitrate(width: Int, height: Int) -> Int {
        let pixels = width * height
        if pixels >= 3840 * 2160 { return 5_000_000 }
        return pixels > 1920 * 1080 ? 2_500_000 : 1_500_000
    }

    /// Largest screen-share picture, width x height, the server forwards in a room of each
    /// class (`joined.limits.maxResolution`). The same values as the server's
    /// internal/sfu/roomclass.go: one class step above the room (2560x1440, 3840x2160,
    /// 7680x4320) with its 1.5 times slack. A class not listed here is not scaled (O3 KU7).
    public static let screenMaxPixels: [String: Int] = [
        "720p": 2560 * 1440 * 3 / 2,
        "1080p": 3840 * 2160 * 3 / 2,
        "2160p": 7680 * 4320 * 3 / 2,
    ]

    /// Size a screen share of `width` x `height` is scaled down to in a room of
    /// `maxResolution`, keeping its proportions (both sides even), or nil when it already
    /// fits, its size is unknown or the class is unknown.
    public static func screenShareSize(width: Int, height: Int, maxResolution: String?) -> (width: Int, height: Int)? {
        guard let cls = maxResolution, let max = screenMaxPixels[cls],
              width > 0, height > 0, width * height > max else { return nil }
        let scale = (Double(max) / (Double(width) * Double(height))).squareRoot()
        var w = Int(Double(width) * scale / 2) * 2
        var h = Int(Double(height) * scale / 2) * 2
        // Floating point may land one step over; step down until it fits.
        while w * h > max {
            if Double(w) / Double(width) >= Double(h) / Double(height) { w -= 2 } else { h -= 2 }
        }
        return (Swift.max(w, 2), Swift.max(h, 2))
    }

    /// `scaleResolutionDownBy` that makes the encoder send at most `screenShareSize`, or nil
    /// when the screen share is sent as it is.
    public static func screenScaleDown(width: Int, height: Int, maxResolution: String?) -> Double? {
        guard let fit = screenShareSize(width: width, height: height, maxResolution: maxResolution) else { return nil }
        return Swift.max(Double(width) / Double(fit.width), Double(height) / Double(fit.height))
    }

    /// The cap to use: what the caller wanted (or the default), never above the server's limit.
    /// A limit of 0 means "unknown".
    public static func cap(wanted: Int?, fallback: Int?, limit: Int) -> Int? {
        let value: Int?
        if let w = wanted, w > 0 { value = w } else { value = fallback }
        guard let v = value else { return limit > 0 ? limit : nil }
        return limit > 0 ? min(v, limit) : v
    }

    /// Simulcast layout for a camera, exactly as protocol section 4.10 prescribes so that a
    /// track looks the same whichever platform published it.
    ///
    /// | shorter side of the capture | encodings | rids, lowest first | scaleResolutionDownBy |
    /// | --- | --- | --- | --- |
    /// | below 270 px | 1 | none (`nil` is returned: one encoding, no rid, `layers` omitted) | none |
    /// | 270 to 539 px | 2 | `h`, `f` | 2, 1 |
    /// | 540 px and up | 3 | `q`, `h`, `f` | 4, 2, 1 |
    /// | unknown (pass 0) | 3 | `q`, `h`, `f` | 4, 2, 1 |
    ///
    /// `layers[].width/height` are the intended encoded size: the capture size divided by the
    /// scale, each dimension rounded down to an even integer (and at least 2). With an unknown
    /// capture size the entries carry the rid only.
    ///
    /// `totalBps` is the budget T of the whole publication (`limits.maxCameraBitrate` applies to
    /// the sum of the layers). Three layers split it 1:3:11 as `floor(T/15)`, `floor(3T/15)` and
    /// the rest; two layers 1:3 as `floor(T/4)` and the rest. The parts add up to exactly T.
    /// Without a budget the encodings carry no `maxBitrate`.
    public static func simulcastPlan(width: Int, height: Int, totalBps: Int?) -> (encodings: [SendEncoding], layers: [TrackLayer])? {
        let sizeKnown = width > 0 && height > 0
        let short = min(width, height)
        if sizeKnown && short < 270 { return nil }
        let three = !sizeKnown || short >= 540
        let rids: [(String, Int)] = three ? [("q", 4), ("h", 2), ("f", 1)] : [("h", 2), ("f", 1)]
        var bitrates: [Int?] = Array(repeating: nil, count: rids.count)
        if let total = totalBps, total > 0 {
            if three {
                let q = total / 15
                let h = 3 * total / 15
                bitrates = [q, h, total - q - h]
            } else {
                let h = total / 4
                bitrates = [h, total - h]
            }
        }
        var encodings: [SendEncoding] = []
        var layers: [TrackLayer] = []
        for (index, entry) in rids.enumerated() {
            let (rid, scale) = entry
            encodings.append(SendEncoding(rid: rid, maxBitrateBps: bitrates[index], scaleResolutionDownBy: Double(scale)))
            if sizeKnown {
                layers.append(TrackLayer(rid: rid, width: evenDown(width / scale), height: evenDown(height / scale)))
            } else {
                layers.append(TrackLayer(rid: rid, width: nil, height: nil))
            }
        }
        return (encodings, layers)
    }

    /// Round down to an even number of pixels, at least 2.
    static func evenDown(_ n: Int) -> Int { max(2, n - (n % 2)) }
}
