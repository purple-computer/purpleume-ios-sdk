import Foundation

// MARK: - Public surface of the engine

/// Options the engine understands. `ConnectOptions` of PurpleumeRTC maps onto this.
public struct EngineOptions: Sendable {
    /// Override the server URL. By default it is derived from the token's region.
    public var rtcUrl: String?
    /// Subscribe to every remote track as it is published. Default true.
    public var autoSubscribe: Bool
    /// Reconnection policy, or `nil` to disable reconnection.
    public var reconnect: ReconnectPolicy?
    /// Called when a fresh connection token is needed: on reconnection after the original token
    /// has expired or was rejected, and after a server restart.
    public var tokenProvider: (@Sendable () async throws -> String)?
    /// Diagnostics only, sent as `join.client.platform`, e.g. `"ios/17.4"`.
    public var platform: String?
    /// Choose among the region's edges and cores (see `ConnectOptions.edge`).
    /// Takes effect only with `EngineDependencies.chooseEndpoints`. Default `.auto`.
    public var edge: EdgeMode
    /// REST API base URL used to look up edges.
    public var apiUrl: String
    /// Open the connection for messages (`RoomEngine.messages`). Default false.
    public var messages: Bool

    public init(
        rtcUrl: String? = nil,
        autoSubscribe: Bool = true,
        reconnect: ReconnectPolicy? = ReconnectPolicy(),
        tokenProvider: (@Sendable () async throws -> String)? = nil,
        platform: String? = nil,
        edge: EdgeMode = .auto,
        apiUrl: String = purpleumeDefaultAPIURL,
        messages: Bool = false
    ) {
        self.rtcUrl = rtcUrl
        self.autoSubscribe = autoSubscribe
        self.reconnect = reconnect
        self.tokenProvider = tokenProvider
        self.platform = platform
        self.edge = edge
        self.apiUrl = apiUrl
        self.messages = messages
    }
}

/// Where to connect in a region, best first, ending with the home: `(region, homeURL, apiUrl,
/// exclude, room)`, `room` being the token's room name ("" when it has none). Never fails; an
/// empty result means the home.
public typealias EndpointChooser = @Sendable (_ region: String, _ homeURL: URL, _ apiUrl: String, _ exclude: [URL], _ room: String) async -> [ConnectionInfo]

/// Everything the engine needs from the outside world.
public struct EngineDependencies: Sendable {
    /// A new, unused transport per connection attempt.
    public var makeTransport: @Sendable () -> SignalingTransport
    /// A new PeerConnection configured with the given ICE servers (unmodified).
    public var makePeer: @Sendable ([WireIceServer]) throws -> PeerConnectionAdapter
    public var scheduler: Scheduler
    public var logger: PurpleumeLogger
    /// Edge selection (`EdgeChooser.shared` in the SDK). `nil`: always the home.
    public var chooseEndpoints: EndpointChooser?

    public init(
        makeTransport: @escaping @Sendable () -> SignalingTransport,
        makePeer: @escaping @Sendable ([WireIceServer]) throws -> PeerConnectionAdapter,
        scheduler: Scheduler = SystemScheduler(),
        logger: PurpleumeLogger = PurpleumeLogger(),
        chooseEndpoints: EndpointChooser? = nil
    ) {
        self.makeTransport = makeTransport
        self.makePeer = makePeer
        self.scheduler = scheduler
        self.logger = logger
        self.chooseEndpoints = chooseEndpoints
    }
}

/// A local track to publish.
public struct PublishRequest: Sendable {
    public var media: LocalMediaHandle
    public var source: TrackSource
    /// The SDK captured the track and stops it when the publication ends.
    public var owned: Bool
    /// Upper bound for the encoded bitrate asked for by the application, bits per second.
    public var maxBitrate: Int?
    /// Capture size of a video track, used for bitrate defaults and simulcast layers.
    public var width: Int
    public var height: Int
    /// Send up to three simulcast layers. Only honoured for `camera`; the server refuses
    /// simulcast screen shares.
    public var simulcast: Bool

    public init(
        media: LocalMediaHandle,
        source: TrackSource,
        owned: Bool,
        maxBitrate: Int? = nil,
        width: Int = 0,
        height: Int = 0,
        simulcast: Bool = false
    ) {
        self.media = media
        self.source = source
        self.owned = owned
        self.maxBitrate = maxBitrate
        self.width = width
        self.height = height
        self.simulcast = simulcast
    }
}

/// Addresses one local publication, or every publication with a source.
public enum PublicationTarget: Sendable, Equatable {
    case sid(String)
    case source(TrackSource)
}

/// The local participant and the room, as of a `joined`.
public struct SessionInfo: Equatable, Sendable {
    public let participantSid: String
    public let identity: String
    public let name: String?
    public let metadata: String?
    public let permissions: ParticipantPermissions
    public let roomName: String
    public let roomSid: String
    public let region: String
    public let moderation: ModerationStatus
    /// Whether video published by the local participant is moderated (`joined.moderation.enabled`).
    public let videoModerationEnabled: Bool
    /// Why moderation that was asked for is not applied: `"remote_not_allowed"`, `"region_none"`,
    /// or a value added later. `nil` when it is applied or was not asked for.
    public let unmoderatedReason: String?
    /// True when this `joined` resumed the previous session (sids unchanged).
    public let resumed: Bool
    /// The node this session is on: the region's home or one of its edges.
    public let connection: ConnectionInfo
    /// `joined.limits`, including the room's `maxResolution`.
    public let limits: RoomLimits
}

public struct ParticipantInfo: Equatable, Sendable {
    public let sid: String
    public let identity: String
    public let name: String?
    public let metadata: String?
}

public struct PublicationInfo: Equatable, Sendable {
    public let sid: String
    public let kind: TrackKind
    public let source: TrackSource
    public let muted: Bool
    public let moderation: TrackModerationState
    public let moderationAction: ModerationAction?
    /// Simulcast layers, lowest resolution first. Empty for a single encoding.
    public let layers: [TrackLayer]
    /// Own publications only: the server holds a mute of the track. Always false for remote ones.
    public var mutedByServer = false
    /// Own publications only: the publisher muted the track itself. Always false for remote ones.
    public var mutedByPublisher = false
    /// Set exactly while `moderation` is `.paused`.
    public var moderationPause: ModerationPause? = nil
}

/// What the engine tells its owner. `identity == nil` means the local participant.
public enum EngineEvent: Sendable {
    case stateChanged(RoomState)
    /// A session started or was resumed. On a non-resumed session every sid is new.
    case session(SessionInfo)
    case participantJoined(ParticipantInfo)
    /// Sid, name or metadata of a known identity changed (after a rejoin or resume).
    case participantUpdated(ParticipantInfo)
    /// `reason`: `participantLeft.reason` as the server sent it (`"left"`, `"kicked"`,
    /// `"timeout"`, ..., open-ended); `nil` when the SDK removed the participant itself (gone
    /// from the room after a resume or rejoin, or replaced by a new session of the same identity).
    case participantLeft(identity: String, reason: String?)
    case localTrackPublished(PublicationInfo, media: LocalMediaHandle)
    case localTrackUnpublished(sid: String)
    case trackPublished(identity: String, PublicationInfo)
    case trackUnpublished(identity: String, sid: String)
    case trackSubscribed(identity: String, sid: String, media: RemoteMediaHandle)
    case trackUnsubscribed(identity: String, sid: String)
    /// A remote publication was muted or unmuted.
    case trackMuted(identity: String?, sid: String, muted: Bool)
    /// One of our own publications: `muted` (`byServer || byPublisher`) or who holds the mute
    /// changed.
    case localTrackMuted(sid: String, muted: Bool, byServer: Bool, byPublisher: Bool)
    /// A `moderation` message: a track was flagged or cleared, or the account's moderation was
    /// paused or resumed. `reason` and `resumesAt` come with `.paused` only; `category` and
    /// `action` mean nothing with `.paused` / `.resumed` (an empty category and `.notify`).
    case moderation(identity: String?, sid: String, state: ModerationState, category: ModerationCategory, action: ModerationAction, incidentId: String?, reason: String?, resumesAt: Date?)
    /// The moderation state of a publication changed without a `moderation` message
    /// (availability change, reconcile after resume). Never announced to the application.
    /// `pause` is set exactly while `state` is `.paused`.
    case publicationModeration(identity: String?, sid: String, state: TrackModerationState, action: ModerationAction?, pause: ModerationPause?)
    /// A `trackModerationStatus` message: one track stopped being analysed, or is analysed again.
    /// With `state == .unavailable` and `failMode == .closed` the server withholds that track.
    case trackModerationStatus(identity: String?, sid: String, state: TrackModerationState, reason: String?, failMode: ModerationFailMode)
    case moderationStatus(ModerationStatus)
    /// `subscribed`, requested quality or priority of a remote publication changed.
    case subscriptionState(identity: String, sid: String, subscribed: Bool, quality: VideoQuality, priority: Int)
    /// The server stopped sending a subscribed track (`subscriptionPaused`).
    case trackPaused(identity: String, sid: String, reason: String)
    /// A paused track is being sent again (`subscriptionResumed`). `reason`: why it had been paused.
    case trackResumed(identity: String, sid: String, reason: String)
    case reconnecting(attempt: Int, delayMs: Int)
    case reconnected(resumed: Bool)
    case disconnected(reason: DisconnectReason, error: PurpleumeError?)
    case connectionQuality(ConnectionQuality)
    case rateLimited(retryAfterMs: Int?)
    case limitExceeded(limit: String, message: String)
}

/// An event with its position in the engine's event order. Engine calls return the sequence
/// number current when they completed, so a consumer applying events in order knows when its
/// model has caught up with the call.
public struct SequencedEvent: Sendable {
    public let seq: Int
    public let event: EngineEvent
}

// MARK: - Internal state

/// How a signaling connection ended.
struct CloseInfo {
    /// WebSocket close code; `1006` when the socket never opened or was dropped locally.
    var code: Int
    var reason: String
    /// The fatal `error` message that preceded the close, if one arrived.
    var fatalError: ErrorMessage?
    /// The advisory `kicked` message that preceded the close, if one arrived.
    var kicked: KickedMessage?
    /// True when the client gave up on the socket itself (liveness timeout, offer timeout).
    var local = false
}

/// Failure of anything pending on a connection that closed.
struct SignalClosedError: Error {
    let info: CloseInfo
}

/// A failed attempt to open a connection and join.
struct JoinFailure: Error {
    let error: PurpleumeError
    /// Close code that decides the retry policy; `nil` for a plain network failure.
    let closeCode: Int?
    let retryAfterMs: Int?
}

/// A value that is settled once. Only ever touched from the engine's isolation.
final class Deferred<T: Sendable> {
    private(set) var result: Result<T, PurpleumeError>?
    var continuations: [CheckedContinuation<T, Error>] = []

    var settled: Bool { result != nil }

    func resolve(_ value: T) {
        guard result == nil else { return }
        result = .success(value)
        let waiting = continuations
        continuations = []
        for c in waiting { c.resume(returning: value) }
    }

    func reject(_ error: PurpleumeError) {
        guard result == nil else { return }
        result = .failure(error)
        let waiting = continuations
        continuations = []
        for c in waiting { c.resume(throwing: error) }
    }
}

/// One WebSocket to a media node. Plain state: every mutation happens inside the engine actor.
final class SignalConn {
    struct Pending {
        let continuation: CheckedContinuation<ServerMessage, Error>
        let timer: Task<Void, Never>
    }

    struct CloseWaiter {
        let continuation: CheckedContinuation<CloseInfo?, Never>
        let timer: Task<Void, Never>
    }

    let id: Int
    let transport: SignalingTransport
    var nextId = 1
    var opened = false
    var done = false
    /// False while the connection is still joining: messages other than replies are kept in
    /// `backlog` and handled once the engine has applied `joined`.
    var adopted = false
    var backlog: [ServerMessage] = []
    var pending: [Int: Pending] = [:]
    var openWaiter: CheckedContinuation<Void, Error>?
    var openTimer: Task<Void, Never>?
    var pump: Task<Void, Never>?
    var keepalive: Task<Void, Never>?
    var lastReceivedAt: Double = 0
    var fatalError: ErrorMessage?
    var kicked: KickedMessage?
    var closeInfo: CloseInfo?
    var closeWaiters: [Int: CloseWaiter] = [:]
    var nextWaiterId = 1
    /// Latest signaling round trip measured from `ping`/`pong`.
    var rttMs: Double?

    init(id: Int, transport: SignalingTransport) {
        self.id = id
        self.transport = transport
    }

    /// True between a successful open and the close.
    var isOpen: Bool { opened && !done }
}

/// What the last `trackModerationStatus {moderation: "unavailable"}` said about one of our own
/// tracks (after a resume: `moderationReason` / `moderationFailMode` of the own track).
struct OwnTrackStatus: Equatable {
    let reason: String?
    let failMode: ModerationFailMode
}

/// Something the local participant publishes, or is about to. Survives a rejoin.
final class PubSlot {
    let id: Int
    let source: TrackSource
    let kind: TrackKind
    let media: LocalMediaHandle
    let owned: Bool
    let encodings: [SendEncoding]
    /// Announced in `publications[].layers`; empty for a single encoding.
    let layers: [TrackLayer]
    var transceiver: TransceiverID?
    var deferred = Deferred<String>()
    /// Set once the server assigned a track sid.
    var sid: String?
    /// When an offer first carried this track (`Scheduler.nowMs`), for the timeout message.
    var offeredAt: Double?
    /// The user muted the track (`setMuted`, or the camera on the way into the background).
    /// Kept apart from the server's mute: a mute the server lifts leaves the user's in force.
    var userMuted = false
    /// The server muted the track (`trackMuted {by: "server"}`, or `mutedBy` of the own track
    /// after a resume): only the server can lift it.
    var serverMuted = false
    /// The track sid the server's mute was last stated for (see `onOwnTrackMuted`).
    var serverMutedSid: String?
    /// What the track sends and reports: the user's and the server's mutes together.
    var muted: Bool { userMuted || serverMuted }
    /// What `localTrackMuted` last reported, to tell when it changed.
    var reported: (muted: Bool, byServer: Bool, byPublisher: Bool) = (false, false, false)
    var moderation: TrackModerationState = .off
    var moderationAction: ModerationAction?
    /// Set exactly while `moderation` is `.paused`.
    var moderationPause: ModerationPause?
    /// The track is `unavailable` for a reason of its own (`trackModerationStatus`), not because
    /// the whole service is down.
    var unavailableByItself = false
    /// Reason and fail mode that came with it; `nil` when the track is not unavailable by itself.
    var trackStatus: OwnTrackStatus?
    var timeout: Task<Void, Never>?

    init(id: Int, source: TrackSource, kind: TrackKind, media: LocalMediaHandle, owned: Bool, encodings: [SendEncoding], layers: [TrackLayer]) {
        self.id = id
        self.source = source
        self.kind = kind
        self.media = media
        self.owned = owned
        self.encodings = encodings
        self.layers = layers
    }

    /// Idle transceivers are only reused for the same kind and the same set of rids: switching
    /// simulcast on or off needs a new transceiver (protocol section 3.2). A single encoding
    /// scaled down (a screen share larger than the room forwards) keeps its scale for
    /// life, so it is only reused for the same scale.
    var poolKey: String {
        let rids = encodings.compactMap { $0.rid }.joined(separator: ",")
        if encodings.count == 1, encodings[0].rid == nil, let scale = encodings[0].scaleResolutionDownBy {
            return kind.rawValue + "/" + rids + "@" + String(scale)
        }
        return kind.rawValue + "/" + rids
    }
}

/// A remote track as announced by the server.
final class RemotePub {
    let sid: String
    let kind: TrackKind
    let source: TrackSource
    var muted: Bool
    var moderation: TrackModerationState = .off
    var moderationAction: ModerationAction?
    /// Set exactly while `moderation` is `.paused`.
    var moderationPause: ModerationPause?
    var layers: [TrackLayer]
    /// True when subscribed, or when a subscription is being established.
    var subscribed = false
    var quality: VideoQuality = .auto
    /// Higher numbers get bandwidth first; equal numbers in the order they were subscribed.
    var priority = 0
    /// What adaptive stream calls for (`setAdaptive`); `nil` while it has no say.
    var adaptive: AdaptiveState?
    /// Set when the publication went away; calls on it then fail.
    var gone = false
    /// The track is `unavailable` for a reason of its own (`trackModerationStatus`).
    var unavailableByItself = false

    init(sid: String, kind: TrackKind, source: TrackSource, muted: Bool, layers: [TrackLayer]) {
        self.sid = sid
        self.kind = kind
        self.source = source
        self.muted = muted
        self.layers = layers
    }

    var info: PublicationInfo {
        PublicationInfo(sid: sid, kind: kind, source: source, muted: muted, moderation: moderation, moderationAction: moderationAction, layers: layers, moderationPause: moderationPause)
    }

    /// The quality asked of the server: the application's, lowered by adaptive stream.
    var wantedQuality: VideoQuality {
        lowerQuality(quality, adaptive?.quality ?? .auto)
    }

    /// False when adaptive stream sees no view of it on screen.
    var seen: Bool { adaptive?.visible ?? true }
}

final class RemotePart {
    var sid: String
    let identity: String
    var name: String?
    var metadata: String?
    var pubs: [String: RemotePub] = [:]

    init(sid: String, identity: String, name: String?, metadata: String?) {
        self.sid = sid
        self.identity = identity
        self.name = name
        self.metadata = metadata
    }

    var info: ParticipantInfo { ParticipantInfo(sid: sid, identity: identity, name: name, metadata: metadata) }
}

/// A remote track the client receives, or asked to receive.
final class SubSlot {
    let pub: RemotePub
    let participant: RemotePart
    let transceiver: TransceiverID
    let deferred = Deferred<Bool>()
    var established = false
    /// The server paused the subscription (`subscriptionPaused`).
    var paused = false
    /// The subscription was paused when the session was resumed and the server has not named
    /// it again yet. Settled by a `subscriptionPaused` (a confirmation, not news) or by the
    /// answer to the ICE-restart offer (it has resumed), protocol section 4.6.
    var pauseUnconfirmed = false
    var pauseReason = "bandwidth"
    /// The quality stated for this subscription in the latest offer.
    var offeredQuality: VideoQuality?
    var timeout: Task<Void, Never>?

    init(pub: RemotePub, participant: RemotePart, transceiver: TransceiverID) {
        self.pub = pub
        self.participant = participant
        self.transceiver = transceiver
    }
}

struct LocalState {
    var sid: String
    var identity: String
    var name: String?
    var metadata: String?
    var permissions: ParticipantPermissions
}

/// A duration for a message: `12.3 s`.
func durationText(_ ms: Double) -> String {
    String(format: "%.1f s", max(0, ms) / 1000)
}

enum EngineConstants {
    /// How long `publish` and `subscribe` wait for the server before failing with `timeout`.
    static let operationTimeoutMs = 15_000
    static let qualityIntervalMs = 5_000
    /// ICE often recovers from `disconnected` by itself; restart only when it does not.
    static let iceDisconnectedGraceMs = 3_000
    /// After a network path change: how long to wait for any sign of life on the socket.
    static let networkProbeMs = 3_000
    /// `trackModerationStatus` messages kept for tracks of our own whose sid is not known yet.
    static let maxEarlyTrackStatus = 8
    /// How long a reconnect waits for `tokenProvider` before counting it as failed.
    static let tokenProviderTimeoutMs = 10_000
}
