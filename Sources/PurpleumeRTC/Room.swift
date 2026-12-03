#if os(iOS)
import AVFoundation
import Combine
import Foundation
import PurpleumeCore
import UIKit

/// A connection to one room as one participant.
///
/// Create with `Room.connect(token:options:)`. A room object is single-use: once
/// `disconnected`, connect again to get a new one.
///
/// The room and everything hanging off it (participants, publications, tracks) live on the main
/// actor and are `ObservableObject`s, so SwiftUI views can observe them directly. The protocol
/// state machine itself runs off the main thread in `PurpleumeCore.RoomEngine`.
@MainActor
public final class Room: ObservableObject {
    // MARK: Connecting

    /// Join the room named in the token. The server is chosen from the token's region.
    /// Returns once joined, with `remoteParticipants` already populated; nothing is published
    /// until you call a `publish*` method. Cancelling the calling task aborts the connect.
    ///
    /// - Parameter token: Connection token minted by your server. Never an API key.
    /// - Throws: `PurpleumeError` `invalidToken`, `unauthorized` (rejected or expired token),
    ///   `forbidden`, `accountSuspended`, `regionAtCapacity`, `rateLimited`, `limitExceeded`,
    ///   `connectionFailed`, `timeout`, `aborted`.
    public static func connect(token: String, options: ConnectOptions = ConnectOptions()) async throws -> Room {
        let logger = PurpleumeLogger(level: options.logLevel, sink: options.logSink)
        WebRTCRuntime.setNativeLogLevel(options.logLevel)
        let engineOptions = EngineOptions(
            rtcUrl: options.rtcUrl,
            autoSubscribe: options.autoSubscribe,
            reconnect: options.reconnect,
            tokenProvider: options.tokenProvider,
            platform: Device.platform,
            edge: options.edge,
            apiUrl: options.apiUrl)
        let dependencies = EngineDependencies(
            makeTransport: { URLSessionWebSocketTransport() },
            makePeer: { try WebRTCRuntime.makePeer(iceServers: $0) },
            scheduler: SystemScheduler(),
            logger: logger,
            chooseEndpoints: { region, homeURL, apiUrl, exclude in
                await EdgeChooser.shared.choose(region: region, homeURL: homeURL, apiUrl: apiUrl, exclude: exclude)
            })
        let engine = try RoomEngine(token: token, options: engineOptions, dependencies: dependencies)
        let connection = await engine.connectionInfo

        // The audio session is configured before the PeerConnection exists, so that WebRTC's
        // audio unit starts with the right category and route.
        let audio = AudioSessionController(options: options.audio)
        let room = Room(engine: engine, options: options, logger: logger, audio: audio, connection: connection)
        audio.activate(onEvent: { [weak room] event in room?.announce(event) })

        let cursor: Int
        do {
            cursor = try await withTaskCancellationHandler {
                try await engine.connect()
            } onCancel: {
                Task { await engine.disconnect() }
            }
        } catch {
            audio.deactivate()
            throw PurpleumeError.wrap(error, fallback: .connectionFailed)
        }
        // Everything up to the cursor describes the room as it was when we joined: it builds
        // the model without being announced.
        room.quietThrough = cursor
        room.startPump()
        await room.waitApplied(cursor)
        room.startPlatformObservers()
        return room
    }

    // MARK: State

    /// Room name, from the token.
    @Published public private(set) var name = ""
    /// Id of this room session (`rm_...`). A room that empties and is joined again gets a new sid.
    @Published public private(set) var sid = ""
    /// Region the room lives in.
    @Published public private(set) var region: RegionId = ""
    /// The node the room is connected to: normally one of the region's edges, a core while no
    /// edge can be used (`ConnectOptions.edge`). Changes only when a reconnect moves the room to
    /// another node.
    @Published public private(set) var connectionInfo: ConnectionInfo
    /// Current lifecycle state.
    @Published public private(set) var state: RoomState = .connecting
    /// Everyone else, keyed by identity.
    @Published public private(set) var remoteParticipants: [String: RemoteParticipant] = [:]
    /// Latest moderation availability for this room, including where frames are analysed
    /// (`processedIn`).
    @Published public private(set) var moderationStatus = ModerationStatus(available: true, failMode: .open)
    /// You.
    public let localParticipant = LocalParticipant()
    /// Call audio routing (speaker, receiver, Bluetooth).
    public let audio: AudioSessionController
    /// Receives every event on the main actor. Events that happened before a delegate or an
    /// `events` consumer existed are delivered to the first one.
    public weak var delegate: RoomDelegate? {
        didSet { if delegate != nil { flushBacklog() } }
    }

    private let engine: RoomEngine
    private let options: ConnectOptions
    private let logger: PurpleumeLogger
    private var videoModerationEnabled = false

    private var pump: Task<Void, Never>?
    private var appliedSeq = 0
    fileprivate var quietThrough = 0
    private var appliedWaiters: [(seq: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var pumpFinished = false

    private var subscribers: [UUID: AsyncStream<RoomEvent>.Continuation] = [:]
    private var backlog: [RoomEvent] = []
    private var hasConsumer = false

    private var cameraCapture: CameraCapture?
    private var screenCapture: ScreenCapture?
    private var cameraMutedForBackground = false
    private var observers: [NSObjectProtocol] = []
    private let network = NetworkMonitor()

    private init(engine: RoomEngine, options: ConnectOptions, logger: PurpleumeLogger, audio: AudioSessionController, connection: ConnectionInfo) {
        self.engine = engine
        self.connectionInfo = connection
        self.options = options
        self.logger = logger
        self.audio = audio
        localParticipant.room = self
    }

    deinit {
        // A room that is dropped without `disconnect()` still leaves cleanly.
        let engine = self.engine
        Task { await engine.disconnect() }
    }

    // MARK: Events

    /// The room's events from now on, in order. Each access returns a new stream; the first
    /// consumer (stream or delegate) also receives what happened since `connect` returned.
    ///
    /// ```swift
    /// for await event in room.events {
    ///     switch event {
    ///     case .trackSubscribed(_, _, let track): videoView.track = track
    ///     case .disconnected(let reason, _): print(reason)
    ///     default: break
    ///     }
    /// }
    /// ```
    public var events: AsyncStream<RoomEvent> {
        let id = UUID()
        var captured: AsyncStream<RoomEvent>.Continuation!
        let stream = AsyncStream<RoomEvent>(bufferingPolicy: .unbounded) { captured = $0 }
        let continuation: AsyncStream<RoomEvent>.Continuation = captured
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers[id] = nil }
        }
        if pumpFinished && backlog.isEmpty {
            continuation.finish()
            return stream
        }
        subscribers[id] = continuation
        hasConsumer = true
        let pending = backlog
        backlog = []
        for event in pending { continuation.yield(event) }
        if pumpFinished { finishSubscribers() }
        return stream
    }

    private func flushBacklog() {
        guard let delegate = delegate else { return }
        hasConsumer = true
        let pending = backlog
        backlog = []
        for event in pending { delegate.room(self, didReceive: event) }
    }

    /// Deliver an event to the application.
    fileprivate func announce(_ event: RoomEvent) {
        if !hasConsumer {
            // Nobody listens yet (the app is between `connect` returning and its first
            // `for await`): keep a bounded backlog for the first consumer.
            backlog.append(event)
            if backlog.count > 512 { backlog.removeFirst(backlog.count - 512) }
            return
        }
        for continuation in subscribers.values { continuation.yield(event) }
        delegate?.room(self, didReceive: event)
    }

    private func finishSubscribers() {
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    private func startPump() {
        let stream = engine.events
        pump = Task { [weak self] in
            for await sequenced in stream {
                guard let room = self else { return }
                room.apply(sequenced)
            }
            self?.pumpEnded()
        }
    }

    private func pumpEnded() {
        pumpFinished = true
        let waiters = appliedWaiters
        appliedWaiters = []
        for waiter in waiters { waiter.continuation.resume() }
        if hasConsumer { finishSubscribers() }
    }

    /// Suspend until the model reflects every engine event up to `seq`.
    private func waitApplied(_ seq: Int) async {
        if appliedSeq >= seq || pumpFinished { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            appliedWaiters.append((seq, c))
        }
    }

    // MARK: Applying engine events to the model

    private func participant(_ identity: String?) -> Participant? {
        guard let identity = identity else { return localParticipant }
        return remoteParticipants[identity]
    }

    private func publication(_ identity: String?, _ sid: String) -> TrackPublication? {
        guard let identity = identity else { return localParticipant.publications[sid] }
        return remoteParticipants[identity]?.publications[sid]
    }

    private func allPublications() -> [TrackPublication] {
        var all: [TrackPublication] = Array(localParticipant.publications.values)
        for p in remoteParticipants.values { all.append(contentsOf: Array(p.publications.values)) }
        return all
    }

    /// Blur and placeholder of a publication's views, from its moderation state. The rule is
    /// `ModerationCover.of` (protocol section 4.8), the same for remote views and for the
    /// local preview: a blur while flagged with action `blur`; the placeholder while the
    /// server sends no media for the track, which is while it is flagged with action `block`
    /// and while it is not analysed under fail mode `closed` (the track's own, from
    /// `trackModerationStatus` or a resumed `joined`, otherwise the room's).
    private func refreshOverlays(_ pub: TrackPublication) {
        let cover = ModerationCover.of(
            state: pub.moderation, action: pub.moderationAction,
            trackFailMode: pub.trackFailMode, roomFailMode: moderationStatus.failMode)
        pub.track?.setOverlays(blurred: options.moderation.autoBlur && cover.blurred, withheld: cover.placeholder)
    }

    private func refreshVideoModerated() {
        localParticipant.videoModerated = videoModerationEnabled && moderationStatus.available
    }

    private func apply(_ sequenced: SequencedEvent) {
        let loud = sequenced.seq > quietThrough
        func tell(_ event: RoomEvent) {
            if loud { announce(event) }
        }

        switch sequenced.event {
        case .stateChanged(let next):
            state = next

        case .session(let info):
            let lp = localParticipant
            lp.sid = info.participantSid
            lp.identity = info.identity
            lp.name = info.name
            lp.metadata = info.metadata
            lp.permissions = info.permissions
            lp.unmoderatedReason = info.unmoderatedReason
            name = info.roomName
            sid = info.roomSid
            region = info.region
            connectionInfo = info.connection
            moderationStatus = info.moderation
            videoModerationEnabled = info.videoModerationEnabled
            refreshVideoModerated()

        case .participantJoined(let info):
            let p = RemoteParticipant(info)
            remoteParticipants[info.identity] = p
            tell(.participantJoined(participant: p))

        case .participantUpdated(let info):
            guard let p = remoteParticipants[info.identity] else { break }
            p.sid = info.sid
            p.name = info.name
            p.metadata = info.metadata

        case .participantLeft(let identity):
            guard let p = remoteParticipants.removeValue(forKey: identity) else { break }
            tell(.participantLeft(participant: p))

        case .localTrackPublished(let info, let media):
            let pub = LocalTrackPublication(info)
            let track = Track(sid: info.sid, kind: info.kind, source: info.source, isLocal: true, mediaHandle: media)
            if info.source == .camera, let capture = cameraCapture {
                track.setMirrored(capture.isFront)
                localParticipant.cameraPosition = capture.isFront ? .front : .back
            }
            pub.track = track
            localParticipant.publications[info.sid] = pub
            refreshOverlays(pub)
            tell(.trackPublished(participant: localParticipant, publication: pub))

        case .localTrackUnpublished(let trackSid):
            guard let pub = localParticipant.publications.removeValue(forKey: trackSid) else { break }
            pub.track?.detach()
            if pub.source == .camera { localParticipant.cameraPosition = nil }
            tell(.trackUnpublished(participant: localParticipant, publication: pub))

        case .trackPublished(let identity, let info):
            guard let p = remoteParticipants[identity] else { break }
            let pub = RemoteTrackPublication(info, identity: identity, room: self)
            p.publications[info.sid] = pub
            tell(.trackPublished(participant: p, publication: pub))

        case .trackUnpublished(let identity, let trackSid):
            guard let p = remoteParticipants[identity], let pub = p.publications.removeValue(forKey: trackSid) else { break }
            tell(.trackUnpublished(participant: p, publication: pub))

        case .trackSubscribed(let identity, let trackSid, let media):
            guard let p = remoteParticipants[identity], let pub = p.publications[trackSid] else { break }
            let track = Track(sid: trackSid, kind: pub.kind, source: pub.source, isLocal: false, mediaHandle: media)
            pub.track = track
            pub.subscribed = true
            refreshOverlays(pub)
            tell(.trackSubscribed(participant: p, publication: pub, track: track))

        case .trackUnsubscribed(let identity, let trackSid):
            guard let p = remoteParticipants[identity], let pub = p.publications[trackSid], let track = pub.track else { break }
            track.detach()
            pub.track = nil
            // A pause ends with the subscription; no `trackResumed` follows.
            pub.paused = false
            tell(.trackUnsubscribed(participant: p, publication: pub, track: track))

        case .trackMuted(let identity, let trackSid, let muted):
            guard let p = participant(identity), let pub = publication(identity, trackSid) else { break }
            pub.muted = muted
            tell(.trackMuted(participant: p, publication: pub, muted: muted))

        case .moderation(let identity, let trackSid, let moderationState, let category, let action, _):
            guard let p = participant(identity), let pub = publication(identity, trackSid) else { break }
            pub.moderation = moderationState == .flagged ? .flagged : .clear
            pub.moderationAction = moderationState == .flagged ? action : nil
            pub.trackFailMode = nil
            refreshOverlays(pub)
            tell(.moderation(participant: p, publication: pub, state: moderationState, category: category, action: action))

        case .publicationModeration(let identity, let trackSid, let moderationState, let action):
            guard let pub = publication(identity, trackSid) else { break }
            pub.moderation = moderationState
            pub.moderationAction = action
            pub.trackFailMode = nil
            refreshOverlays(pub)

        case .trackModerationStatus(let identity, let trackSid, let moderationState, let reason, let failMode):
            guard let p = participant(identity), let pub = publication(identity, trackSid) else { break }
            pub.moderation = moderationState
            if moderationState != .flagged { pub.moderationAction = nil }
            // The fail mode applies to this track only, for as long as it is unavailable.
            pub.trackFailMode = moderationState == .unavailable ? failMode : nil
            refreshOverlays(pub)
            tell(.trackModerationStatus(participant: p, publication: pub, moderation: moderationState, reason: reason, failMode: failMode))

        case .moderationStatus(let status):
            moderationStatus = status
            refreshVideoModerated()
            for pub in allPublications() { refreshOverlays(pub) }
            tell(.moderationStatus(status))

        case .subscriptionState(let identity, let trackSid, let subscribed, let quality, let priority):
            guard let pub = remoteParticipants[identity]?.publications[trackSid] else { break }
            pub.subscribed = subscribed
            pub.quality = quality
            pub.priority = priority
            if !subscribed { pub.paused = false }

        case .trackPaused(let identity, let trackSid, let reason):
            guard let p = remoteParticipants[identity], let pub = p.publications[trackSid] else { break }
            pub.paused = true
            tell(.trackPaused(participant: p, publication: pub, reason: reason))

        case .trackResumed(let identity, let trackSid, let reason):
            guard let p = remoteParticipants[identity], let pub = p.publications[trackSid] else { break }
            pub.paused = false
            tell(.trackResumed(participant: p, publication: pub, reason: reason))

        case .reconnecting(let attempt, let delayMs):
            tell(.reconnecting(attempt: attempt, delayMs: delayMs))

        case .reconnected(let resumed):
            tell(.reconnected(resumed: resumed))

        case .disconnected(let reason, let error):
            tearDownPlatform()
            for pub in allPublications() { pub.track?.detach() }
            tell(.disconnected(reason: reason, error: error))

        case .connectionQuality(let quality):
            localParticipant.connectionQuality = quality
            tell(.connectionQuality(participant: localParticipant, quality: quality))

        case .rateLimited(let retryAfterMs):
            tell(.rateLimited(retryAfterMs: retryAfterMs))

        case .limitExceeded(let limit, let message):
            tell(.limitExceeded(limit: limit, message: message))
        }

        appliedSeq = sequenced.seq
        if !appliedWaiters.isEmpty {
            let ready = appliedWaiters.filter { $0.seq <= appliedSeq }
            appliedWaiters.removeAll { $0.seq <= appliedSeq }
            for waiter in ready { waiter.continuation.resume() }
        }
    }

    // MARK: Stats and disconnect

    /// Take a normalized summary of the connection.
    ///
    /// - Throws: `PurpleumeError` `notConnected` unless the state is `connected`.
    public func stats() async throws -> RoomStats {
        do {
            return try await engine.stats()
        } catch {
            throw PurpleumeError.wrap(error)
        }
    }

    /// Leave the room: stops what the SDK captured, detaches all tracks, and emits
    /// `disconnected` with reason `clientInitiated`. Safe to call in any state and more than
    /// once. Never throws.
    public func disconnect() async {
        await engine.disconnect()
        let cursor = await engine.cursor
        await waitApplied(cursor)
        tearDownPlatform()
    }

    // MARK: Publishing (called by LocalParticipant)

    private func rethrow<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw PurpleumeError.wrap(error)
        }
    }

    private func finishPublish(_ request: PublishRequest) async throws -> LocalTrackPublication {
        let result = try await engine.publish(request)
        await waitApplied(result.cursor)
        guard let pub = localParticipant.publications[result.sid] else {
            // The publication ended again before the caller could see it (a rejoin, a disconnect).
            throw PurpleumeError(.notConnected, "the publication is gone")
        }
        return pub
    }

    func publishCamera(_ cameraOptions: CameraOptions) async throws -> LocalTrackPublication {
        try await rethrow {
            // Fail before the camera starts when the room cannot take the publication.
            try await engine.preflightPublish(source: .camera, kind: .video)
            guard await CaptureAuthorization.request(.video) else {
                throw PurpleumeError(.devicePermissionDenied, "permission to use the camera was denied")
            }
            let capture = CameraCapture()
            let size = try await capture.start(
                front: cameraOptions.position == .front,
                width: cameraOptions.width, height: cameraOptions.height, fps: cameraOptions.frameRate)
            cameraCapture = capture
            cameraMutedForBackground = false
            do {
                return try await finishPublish(PublishRequest(
                    media: capture.media, source: .camera, owned: true, maxBitrate: cameraOptions.maxBitrate,
                    width: size.width, height: size.height, simulcast: cameraOptions.simulcast))
            } catch {
                if cameraCapture === capture { cameraCapture = nil }
                throw error
            }
        }
    }

    func publishMicrophone(_ microphoneOptions: MicrophoneOptions) async throws -> LocalTrackPublication {
        try await rethrow {
            try await engine.preflightPublish(source: .microphone, kind: .audio)
            guard await CaptureAuthorization.request(.audio) else {
                throw PurpleumeError(.devicePermissionDenied, "permission to use the microphone was denied")
            }
            let media = MicrophoneCapture.make(
                echoCancellation: microphoneOptions.echoCancellation,
                noiseSuppression: microphoneOptions.noiseSuppression,
                autoGainControl: microphoneOptions.autoGainControl)
            return try await finishPublish(PublishRequest(media: media, source: .microphone, owned: true))
        }
    }

    func publishScreen(_ screenOptions: ScreenOptions) async throws -> LocalTrackPublication {
        try await rethrow {
            try await engine.preflightPublish(source: .screen, kind: .video)
            let capture = ScreenCapture()
            let screen = Device.screenPixelSize
            let size = try await capture.start(fps: screenOptions.frameRate, screenWidth: screen.width, screenHeight: screen.height)
            screenCapture = capture
            do {
                // Never simulcast: the server refuses it for a screen share.
                return try await finishPublish(PublishRequest(
                    media: capture.media, source: .screen, owned: true, maxBitrate: screenOptions.maxBitrate,
                    width: size.width, height: size.height, simulcast: false))
            } catch {
                if screenCapture === capture { screenCapture = nil }
                throw error
            }
        }
    }

    /// Publish a track the application created (see WebRTCInterop.swift).
    func publishExternal(media: LocalMediaHandle, source: TrackSource, options trackOptions: PublishTrackOptions) async throws -> LocalTrackPublication {
        try await rethrow {
            try await finishPublish(PublishRequest(
                media: media, source: source, owned: false, maxBitrate: trackOptions.maxBitrate,
                width: trackOptions.width, height: trackOptions.height, simulcast: trackOptions.simulcast))
        }
    }

    func unpublish(_ target: PublicationTarget, source: TrackSource) async throws {
        try await rethrow {
            let cursor = try await engine.unpublish(target)
            await waitApplied(cursor)
        }
        // The engine stopped the capture behind the track; drop our reference to it.
        if source == .camera, localParticipant.getPublication(.camera) == nil { cameraCapture = nil }
        if source == .screen, localParticipant.getPublication(.screen) == nil { screenCapture = nil }
    }

    func setMuted(_ target: PublicationTarget, muted: Bool) async throws {
        try await rethrow {
            let cursor = try await engine.setMuted(target, muted: muted)
            await waitApplied(cursor)
        }
        // An explicit choice by the user overrides what the background handling remembered.
        cameraMutedForBackground = false
    }

    func switchCamera() async throws {
        guard let capture = cameraCapture, let pub = localParticipant.getPublication(.camera) else {
            throw PurpleumeError(.notConnected, "the camera is not published")
        }
        try await rethrow { try await capture.switchPosition() }
        pub.track?.setMirrored(capture.isFront)
        localParticipant.cameraPosition = capture.isFront ? .front : .back
    }

    // MARK: Subscribing (called by RemoteTrackPublication)

    func subscribe(_ pub: RemoteTrackPublication) async throws -> Track {
        try await rethrow {
            let cursor = try await engine.subscribe(trackSid: pub.sid)
            await waitApplied(cursor)
            guard let track = pub.track else {
                throw PurpleumeError(.notConnected, "the publication is gone")
            }
            return track
        }
    }

    func unsubscribe(_ pub: RemoteTrackPublication) async throws {
        try await rethrow {
            let cursor = try await engine.unsubscribe(trackSid: pub.sid)
            await waitApplied(cursor)
        }
    }

    func setQuality(_ pub: RemoteTrackPublication, _ quality: VideoQuality) {
        let engine = self.engine
        let trackSid = pub.sid
        Task { await engine.setQuality(trackSid: trackSid, quality: quality) }
    }

    func setPriority(_ pub: RemoteTrackPublication, _ priority: Int) {
        let engine = self.engine
        let trackSid = pub.sid
        Task { await engine.setPriority(trackSid: trackSid, priority: priority) }
    }

    // MARK: App lifecycle and network

    private func startPlatformObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.appDidEnterBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.appWillEnterForeground() }
        })
        let engine = self.engine
        network.start {
            Task { await engine.networkChanged() }
        }
    }

    private func tearDownPlatform() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        network.stop()
        audio.deactivate()
        cameraCapture = nil
        screenCapture = nil
    }

    /// iOS does not let a backgrounded app use the camera. Stop capturing, and tell the room
    /// the camera is muted so that others see a muted track rather than a frozen picture.
    /// Audio keeps flowing when the app declares the `audio` background mode; without it iOS
    /// suspends the app and the SDK reconnects when it comes back.
    private func appDidEnterBackground() async {
        guard state != .disconnected, let capture = cameraCapture,
              let pub = localParticipant.getPublication(.camera) else { return }
        await capture.pause()
        if !pub.muted {
            cameraMutedForBackground = true
            _ = try? await engine.setMuted(.source(.camera), muted: true)
        }
        if !Device.hasAudioBackgroundMode {
            logger.info("the app has no audio background mode: the call is suspended until it returns to the foreground")
        }
    }

    private func appWillEnterForeground() async {
        guard state != .disconnected else { return }
        // The socket may have died while suspended: probe it now instead of waiting for the keepalive.
        await engine.networkChanged()
        guard let capture = cameraCapture, localParticipant.getPublication(.camera) != nil else { return }
        do {
            try await capture.resume()
        } catch {
            logger.warn("the camera could not be restarted after returning to the foreground")
            return
        }
        if cameraMutedForBackground {
            cameraMutedForBackground = false
            _ = try? await engine.setMuted(.source(.camera), muted: false)
        }
    }
}
#endif
