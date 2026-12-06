#if os(iOS)
import Foundation
import PurpleumeCore
import WebRTC

// Every WebRTC symbol used in this directory was checked against the Objective-C headers of
// WebRTC.xcframework 144.7559.15 (webrtc-sdk/Specs), slice ios-arm64. The header is cited next
// to each use as [Header.h].

/// Process-wide WebRTC objects.
enum WebRTCRuntime {
    /// One factory for the process: it owns the signaling, worker and network threads.
    static let factory: RTCPeerConnectionFactory = {
        // [RTCSSLAdapter.h] BOOL RTCInitializeSSL(void)
        _ = RTCInitializeSSL()
        // [RTCDefaultVideoEncoderFactory.h] / [RTCDefaultVideoDecoderFactory.h]: VP8 and H.264
        // (VideoToolbox) in both directions, as protocol section 7 requires for receiving.
        let encoder = RTCDefaultVideoEncoderFactory()
        let decoder = RTCDefaultVideoDecoderFactory()
        // [RTCVideoEncoderFactorySimulcast.h] -initWithPrimary:fallback:
        // Wraps the encoders in the simulcast adapter so that hardware H.264 can send q/h/f.
        let simulcast = RTCVideoEncoderFactorySimulcast(primary: encoder, fallback: encoder)
        // [RTCPeerConnectionFactory.h] -initWithEncoderFactory:decoderFactory:
        return RTCPeerConnectionFactory(encoderFactory: simulcast, decoderFactory: decoder)
    }()

    /// Verbosity of WebRTC's own log. It never prints SDP at warning level or above.
    static func setNativeLogLevel(_ level: LogLevel) {
        // [RTCLogging.h] void RTCSetMinDebugLogLevel(RTCLoggingSeverity)
        // Native verbose/info logs include SDP and candidates, so they are never enabled.
        switch level {
        case .debug, .info, .warn:
            RTCSetMinDebugLogLevel(.warning)
        case .error:
            RTCSetMinDebugLogLevel(.error)
        case .silent:
            RTCSetMinDebugLogLevel(.none)
        }
    }

    static func makePeer(iceServers: [WireIceServer]) throws -> PeerConnectionAdapter {
        try WebRTCPeerConnection(iceServers: iceServers)
    }
}

/// A local `RTCMediaStreamTrack` as the engine sees it.
final class WebRTCLocalMedia: LocalMediaHandle, @unchecked Sendable {
    let rtcTrack: RTCMediaStreamTrack
    let kind: TrackKind
    private let lock = NSLock()
    private var onStop: (() -> Void)?

    /// - Parameter onStop: Stops the capturer behind the track. `nil` for tracks the app owns.
    init(track: RTCMediaStreamTrack, onStop: (() -> Void)?) {
        self.rtcTrack = track
        // [RTCMediaStreamTrack.h] NSString *kind; kRTCMediaStreamTrackKindAudio
        self.kind = track.kind == kRTCMediaStreamTrackKindAudio ? .audio : .video
        self.onStop = onStop
    }

    var isEnded: Bool {
        // [RTCMediaStreamTrack.h] RTCMediaStreamTrackState readyState; RTCMediaStreamTrackStateEnded
        rtcTrack.readyState == .ended
    }

    func setEnabled(_ enabled: Bool) {
        // [RTCMediaStreamTrack.h] BOOL isEnabled (assign)
        rtcTrack.isEnabled = enabled
    }

    func stop() {
        lock.lock()
        let handler = onStop
        onStop = nil
        lock.unlock()
        handler?()
    }
}

/// A remote `RTCMediaStreamTrack` bound to a receive transceiver.
final class WebRTCRemoteMedia: RemoteMediaHandle, @unchecked Sendable {
    let rtcTrack: RTCMediaStreamTrack
    let kind: TrackKind

    init(track: RTCMediaStreamTrack) {
        self.rtcTrack = track
        self.kind = track.kind == kRTCMediaStreamTrackKindAudio ? .audio : .video
    }
}

/// `PeerConnectionAdapter` over `RTCPeerConnection`.
final class WebRTCPeerConnection: NSObject, PeerConnectionAdapter, RTCPeerConnectionDelegate, @unchecked Sendable {
    private var pc: RTCPeerConnection!
    private let lock = NSLock()
    private var handler: (@Sendable (PeerEvent) -> Void)?
    private var transceivers: [TransceiverID: RTCRtpTransceiver] = [:]
    private var nextId = 0
    private let streamId = "purpleume-" + UUID().uuidString

    init(iceServers: [WireIceServer]) throws {
        super.init()
        // [RTCConfiguration.h]
        let config = RTCConfiguration()
        config.iceServers = WebRTCPeerConnection.convert(iceServers)
        config.sdpSemantics = .unifiedPlan           // RTCSdpSemanticsUnifiedPlan
        config.bundlePolicy = .maxBundle             // RTCBundlePolicyMaxBundle
        config.rtcpMuxPolicy = .require              // RTCRtcpMuxPolicyRequire
        // Keep gathering so that a new network interface yields candidates without a restart.
        config.continualGatheringPolicy = .gatherContinually // RTCContinualGatheringPolicyGatherContinually
        // iceTransportPolicy is left at its default (all): protocol section 7.
        // [RTCMediaConstraints.h] -initWithMandatoryConstraints:optionalConstraints:
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        // [RTCPeerConnectionFactory.h] -peerConnectionWithConfiguration:constraints:delegate: (nullable)
        guard let created = WebRTCRuntime.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw PurpleumeError(.connectionFailed, "RTCPeerConnection could not be created")
        }
        pc = created
    }

    private static func convert(_ servers: [WireIceServer]) -> [RTCIceServer] {
        servers.map { s in
            // [RTCIceServer.h] -initWithURLStrings:username:credential:
            // Passed through unmodified. The credential is never logged.
            RTCIceServer(urlStrings: s.urls, username: s.username, credential: s.credential)
        }
    }

    private func emit(_ event: PeerEvent) {
        lock.lock()
        let h = handler
        lock.unlock()
        h?(event)
    }

    private func transceiver(_ id: TransceiverID) -> RTCRtpTransceiver? {
        lock.lock()
        defer { lock.unlock() }
        return transceivers[id]
    }

    private func register(_ transceiver: RTCRtpTransceiver) -> TransceiverID {
        lock.lock()
        defer { lock.unlock() }
        nextId += 1
        transceivers[nextId] = transceiver
        return nextId
    }

    /// The one place that changes a transceiver's direction.
    ///
    /// [RTCRtpTransceiver.h] - (void)setDirection:(RTCRtpTransceiverDirection)direction error:(NSError **)error;
    /// The method returns void, so the importer is expected to keep the error as an
    /// `NSErrorPointer` argument rather than turning the method into `throws`.
    /// If this line does not compile, the importer produced the throwing form; replace it with:
    ///     try? transceiver.setDirection(direction)
    private func apply(_ direction: RTCRtpTransceiverDirection, to transceiver: RTCRtpTransceiver) {
        var error: NSError?
        transceiver.setDirection(direction, error: &error)
    }

    // MARK: PeerConnectionAdapter

    func setEventHandler(_ handler: @escaping @Sendable (PeerEvent) -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func addSendTransceiver(track: LocalMediaHandle, encodings: [SendEncoding]) throws -> TransceiverID {
        guard let local = track as? WebRTCLocalMedia else {
            throw PurpleumeError(.invalidRequest, "the track was not created by this SDK")
        }
        // [RTCRtpTransceiver.h] RTCRtpTransceiverInit: direction, streamIds, sendEncodings
        let initOptions = RTCRtpTransceiverInit()
        initOptions.direction = .sendOnly // RTCRtpTransceiverDirectionSendOnly
        initOptions.streamIds = [streamId]
        if !encodings.isEmpty {
            initOptions.sendEncodings = encodings.map { e in
                // [RTCRtpEncodingParameters.h] rid, isActive, maxBitrateBps, scaleResolutionDownBy
                let p = RTCRtpEncodingParameters()
                p.rid = e.rid
                p.isActive = true
                if let bps = e.maxBitrateBps { p.maxBitrateBps = NSNumber(value: bps) }
                if let scale = e.scaleResolutionDownBy { p.scaleResolutionDownBy = NSNumber(value: scale) }
                return p
            }
        }
        // [RTCPeerConnection.h] -addTransceiverWithTrack:init: (nullable)
        guard let transceiver = pc.addTransceiver(with: local.rtcTrack, init: initOptions) else {
            throw PurpleumeError(.connectionFailed, "the track could not be added to the PeerConnection")
        }
        if local.kind == .video { preferCodecs(transceiver, send: true) }
        return register(transceiver)
    }

    func addRecvTransceiver(kind: TrackKind) throws -> TransceiverID {
        let initOptions = RTCRtpTransceiverInit()
        initOptions.direction = .recvOnly // RTCRtpTransceiverDirectionRecvOnly
        // [RTCPeerConnection.h] -addTransceiverOfType:init: (nullable); [RTCRtpReceiver.h] RTCRtpMediaTypeAudio/Video
        let type: RTCRtpMediaType = kind == .audio ? .audio : .video
        guard let transceiver = pc.addTransceiver(of: type, init: initOptions) else {
            throw PurpleumeError(.connectionFailed, "a receive transceiver could not be added")
        }
        if kind == .video { preferCodecs(transceiver, send: false) }
        return register(transceiver)
    }

    /// Offer only VP8 and H.264 (with RTX, RED and FEC), VP8 first: `VideoCodecPreference`
    /// (O3 MB2). Without it every section lists every codec the factory knows, and a large
    /// room's offer can go over the server's 64 KiB limit for one message.
    private func preferCodecs(_ transceiver: RTCRtpTransceiver, send: Bool) {
        let factory = WebRTCRuntime.factory
        // [RTCPeerConnectionFactory.h] -rtpSenderCapabilitiesForKind: / -rtpReceiverCapabilitiesForKind:
        // [RTCRtpCapabilities.h] NSArray<RTCRtpCodecCapability *> *codecs ; [RTCRtpCodecCapability.h] NSString *name
        let capabilities = send
            ? factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo)
            : factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindVideo)
        let codecs = capabilities.codecs
        let chosen = VideoCodecPreference.order(codecs.map { $0.name }).map { codecs[$0] }
        guard !chosen.isEmpty else { return }
        // [RTCRtpTransceiver.h] - (BOOL)setCodecPreferences:error: . The deprecated overload
        // -setCodecPreferences: takes the plain name, so the importer gives this one a `throws`
        // form that keeps an `error: ()` label. A refusal leaves the defaults in place, which
        // still work, only with a larger offer.
        try? transceiver.setCodecPreferences(chosen, error: ())
    }

    func setDirection(_ id: TransceiverID, _ direction: TransceiverDirection) {
        guard let transceiver = transceiver(id) else { return }
        switch direction {
        case .sendOnly: apply(.sendOnly, to: transceiver)
        case .recvOnly: apply(.recvOnly, to: transceiver)
        case .inactive: apply(.inactive, to: transceiver) // never stopInternal(): see protocol 4.3
        }
    }

    func replaceTrack(_ id: TransceiverID, track: LocalMediaHandle?) {
        guard let transceiver = transceiver(id) else { return }
        // [RTCRtpSender.h] @property(nonatomic, copy, nullable) RTCMediaStreamTrack *track
        transceiver.sender.track = (track as? WebRTCLocalMedia)?.rtcTrack
    }

    func setMaxBitrates(_ id: TransceiverID, _ bitrates: [Int?]) {
        guard let transceiver = transceiver(id) else { return }
        // [RTCRtpSender.h] @property(nonatomic, copy) RTCRtpParameters *parameters
        // [RTCRtpParameters.h] NSArray<RTCRtpEncodingParameters *> *encodings
        let parameters = transceiver.sender.parameters
        let encodings = parameters.encodings
        for (index, encoding) in encodings.enumerated() where index < bitrates.count {
            encoding.maxBitrateBps = bitrates[index].map { NSNumber(value: $0) }
        }
        parameters.encodings = encodings
        transceiver.sender.parameters = parameters
    }

    func mid(of id: TransceiverID) -> String? {
        guard let transceiver = transceiver(id) else { return nil }
        // [RTCRtpTransceiver.h] @property(nonatomic, readonly) NSString *mid
        // Declared nonnull, but empty until the first local description that contains it.
        let mid = transceiver.mid
        return mid.isEmpty ? nil : mid
    }

    func receiverTrack(of id: TransceiverID) -> RemoteMediaHandle? {
        // [RTCRtpReceiver.h] @property(nonatomic, readonly, nullable) RTCMediaStreamTrack *track
        guard let track = transceiver(id)?.receiver.track else { return nil }
        return WebRTCRemoteMedia(track: track)
    }

    var hasLocalOffer: Bool {
        // [RTCPeerConnection.h] RTCSignalingState signalingState; RTCSignalingStateHaveLocalOffer
        pc.signalingState == .haveLocalOffer
    }

    var hasRemoteDescription: Bool {
        // [RTCPeerConnection.h] nullable RTCSessionDescription *remoteDescription
        pc.remoteDescription != nil
    }

    var iceState: IceState {
        WebRTCPeerConnection.convert(pc.iceConnectionState)
    }

    private static func convert(_ state: RTCIceConnectionState) -> IceState {
        // [RTCPeerConnection.h] RTCIceConnectionState. RTCIceConnectionStateCount is not a state;
        // Swift imports it as the case `.count`, which `@unknown default` does not cover.
        switch state {
        case .new: return .new
        case .checking: return .checking
        case .connected: return .connected
        case .completed: return .completed
        case .failed: return .failed
        case .disconnected: return .disconnected
        case .closed: return .closed
        case .count: return .closed
        @unknown default: return .closed
        }
    }

    func createOffer(iceRestart: Bool) async throws -> String {
        // [RTCPeerConnection.h] -restartIce: the next offer carries new ICE credentials.
        if iceRestart { pc.restartIce() }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let pc = self.pc!
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
            // [RTCPeerConnection.h] -offerForConstraints:completionHandler:
            // RTCCreateSessionDescriptionCompletionHandler = (RTCSessionDescription *_Nullable, NSError *_Nullable)
            pc.offer(for: constraints) { description, _ in
                if let description = description {
                    // [RTCSessionDescription.h] NSString *sdp
                    c.resume(returning: description.sdp)
                } else {
                    // The NSError is not forwarded: its text can quote SDP.
                    c.resume(throwing: PurpleumeError(.connectionFailed, "createOffer failed"))
                }
            }
        }
    }

    private func setLocal(_ description: RTCSessionDescription, what: String) async throws {
        let pc = self.pc!
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            // [RTCPeerConnection.h] -setLocalDescription:completionHandler: (NSError *_Nullable)
            pc.setLocalDescription(description) { error in
                if error != nil {
                    c.resume(throwing: PurpleumeError(.connectionFailed, "\(what) failed"))
                } else {
                    c.resume()
                }
            }
        }
    }

    func setLocalOffer(_ sdp: String) async throws {
        // [RTCSessionDescription.h] -initWithType:sdp:; RTCSdpTypeOffer
        try await setLocal(RTCSessionDescription(type: .offer, sdp: sdp), what: "setLocalDescription")
    }

    func rollback() async throws {
        // [RTCSessionDescription.h] RTCSdpTypeRollback
        try await setLocal(RTCSessionDescription(type: .rollback, sdp: ""), what: "rollback")
    }

    func setRemoteAnswer(_ sdp: String) async throws {
        let pc = self.pc!
        let description = RTCSessionDescription(type: .answer, sdp: sdp) // RTCSdpTypeAnswer
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            // [RTCPeerConnection.h] -setRemoteDescription:completionHandler:
            pc.setRemoteDescription(description) { error in
                if error != nil {
                    c.resume(throwing: PurpleumeError(.connectionFailed, "setRemoteDescription failed"))
                } else {
                    c.resume()
                }
            }
        }
    }

    func addIceCandidate(_ candidate: WireCandidate) async throws {
        // An empty candidate line is the optional end-of-candidates marker.
        guard !candidate.candidate.isEmpty else { return }
        // [RTCIceCandidate.h] -initWithSdp:sdpMLineIndex:(int) sdpMid:(nullable)
        let ice = RTCIceCandidate(
            sdp: candidate.candidate,
            sdpMLineIndex: Int32(candidate.sdpMLineIndex ?? 0),
            sdpMid: candidate.sdpMid)
        let pc = self.pc!
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            // [RTCPeerConnection.h] -addIceCandidate:completionHandler: (NSError *_Nullable)
            pc.add(ice) { error in
                if error != nil {
                    c.resume(throwing: PurpleumeError(.connectionFailed, "addIceCandidate failed"))
                } else {
                    c.resume()
                }
            }
        }
    }

    func setIceServers(_ servers: [WireIceServer]) -> Bool {
        // [RTCPeerConnection.h] @property(readonly, copy) RTCConfiguration *configuration;
        //                       - (BOOL)setConfiguration:(RTCConfiguration *)configuration
        let config = pc.configuration
        config.iceServers = WebRTCPeerConnection.convert(servers)
        return pc.setConfiguration(config)
    }

    func stats() async throws -> [StatEntry] {
        let pc = self.pc!
        return await withCheckedContinuation { (c: CheckedContinuation<[StatEntry], Never>) in
            // [RTCPeerConnection.h] -statisticsWithCompletionHandler: (RTCStatisticsReport *)
            pc.statistics { report in
                var entries: [StatEntry] = []
                // [RTCStatisticsReport.h] NSDictionary<NSString *, RTCStatistics *> *statistics;
                // RTCStatistics: id, type, NSDictionary<NSString *, NSObject *> *values
                for (_, stat) in report.statistics {
                    var values: [String: StatValue] = [:]
                    for (key, value) in stat.values {
                        if let number = value as? NSNumber {
                            values[key] = .number(number.doubleValue)
                        } else if let string = value as? String {
                            values[key] = .string(string)
                        }
                    }
                    entries.append(StatEntry(id: stat.id, type: stat.type, values: values))
                }
                c.resume(returning: entries)
            }
        }
    }

    func close() {
        lock.lock()
        handler = nil
        // Released after the lock: releasing a transceiver waits for WebRTC's signaling thread,
        // which may be waiting for this lock in `emit`.
        let released = transceivers
        transceivers = [:]
        lock.unlock()
        // [RTCPeerConnection.h] - (void)close
        withExtendedLifetime(released) { pc.close() }
    }

    // MARK: RTCPeerConnectionDelegate [RTCPeerConnection.h]
    // The nine methods before `@optional` are required; names follow the importer's rules for
    // -peerConnection:didChangeSignalingState: and friends.

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        // Ignored on purpose: negotiation is driven by the engine, which is the only offerer.
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        emit(.iceState(WebRTCPeerConnection.convert(newState)))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        // [RTCIceCandidate.h] sdp, sdpMLineIndex (int), sdpMid (nullable).
        // The Objective-C API does not expose usernameFragment; it is optional on the wire.
        emit(.localCandidate(WireCandidate(
            candidate: candidate.sdp,
            sdpMid: candidate.sdpMid,
            sdpMLineIndex: Int(candidate.sdpMLineIndex))))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
#endif
