import Foundation

/// Version reported in `join.client.version`.
public let purpleumeSDKVersion = "0.1.0-beta.5"

/// Region id, normally `"global"` (purpleUme places the room).
public typealias RegionId = String

/// What a track captures.
public enum TrackSource: String, Sendable, Codable, CaseIterable {
    case camera
    case microphone
    case screen
}

/// Media kind of a track.
public enum TrackKind: String, Sendable, Codable {
    case audio
    case video
}

/// Category a video track was flagged for. Open-ended: the server may add categories.
public struct ModerationCategory: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let sexual = ModerationCategory(rawValue: "sexual")
    public static let violence = ModerationCategory(rawValue: "violence")
    public static let dangerous = ModerationCategory(rawValue: "dangerous")
}

/// Action the project configured for a moderation category.
public enum ModerationAction: String, Sendable {
    /// Event only.
    case notify
    /// Clients blur the track while it is flagged.
    case blur
    /// The server stops forwarding the track.
    case block
    /// The server removes the participant.
    case disconnect

    /// An unknown action is treated as `notify` (protocol section 8).
    public init(wire: String?) {
        self = ModerationAction(rawValue: wire ?? "") ?? .notify
    }
}

/// What a `moderation` message says about a track.
public enum ModerationState: String, Sendable {
    case flagged
    case clear
    /// The account's moderation was paused: the track is not analysed (fail mode `open`: it keeps
    /// flowing; `closed`: the server holds it back).
    /// `reason` and `resumesAt` of the event say why and until when; `category` and `action`
    /// carry nothing.
    case paused
    /// The account's moderation resumed: the track is analysed again (`clear`).
    case resumed
}

/// Moderation state of a publication.
public enum TrackModerationState: String, Sendable {
    /// The track is not moderated (audio, or moderation disabled).
    case off
    case clear
    case flagged
    /// Moderation is temporarily down for this room.
    case unavailable
    /// The account's moderation is paused (`TrackPublication.moderationPause` says why): the
    /// track is not analysed (fail mode `open`: it keeps flowing; `closed`: the server holds it
    /// back) and is never blurred or covered.
    case paused

    public init(wire: String?) {
        self = TrackModerationState(rawValue: wire ?? "") ?? .off
    }
}

/// Why the account's moderation is paused, and when it resumes by itself if that is known.
public struct ModerationPause: Equatable, Sendable {
    /// `"quota"` (the Free plan's moderation minutes or the free allowance are used up) or
    /// `"review"` (the account's sign-up is under review). Open-ended: an unknown value is
    /// passed through as it is.
    public let reason: String
    /// When moderation resumes by itself (the next billing period, with `"quota"`); `nil` when
    /// no date is known.
    public let resumesAt: Date?

    public init(reason: String, resumesAt: Date? = nil) {
        self.reason = reason
        self.resumesAt = resumesAt
    }

    /// An RFC 3339 time, with or without a fraction; `nil` when absent or unreadable.
    static func date(_ s: String?) -> Date? {
        guard let s = s, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// The pause a Track object states: present exactly while `moderation` is `paused`. A
    /// missing member (which the protocol does not allow) still gives a pause, with an empty
    /// reason.
    static func of(_ state: TrackModerationState, _ wire: WireModerationPause?) -> ModerationPause? {
        guard state == .paused else { return nil }
        return ModerationPause(reason: wire?.reason ?? "", resumesAt: date(wire?.resumesAt))
    }
}

/// What happens to moderated video while moderation is unavailable.
public enum ModerationFailMode: String, Sendable {
    /// Video keeps flowing.
    case open
    /// Video is withheld until moderation recovers.
    case closed

    public init(wire: String?) {
        self = wire == "closed" ? .closed : .open
    }
}

/// Latest moderation availability for a room.
public struct ModerationStatus: Equatable, Sendable {
    /// False while moderation is unavailable.
    public let available: Bool
    /// What happens to moderated video while unavailable.
    public let failMode: ModerationFailMode
    /// Region whose moderation service analyses the frames right now. It differs from the
    /// room's region when that region has no moderation of its own or has failed over to
    /// another one. `nil` while frames are analysed nowhere: every `joined` and every
    /// `moderationStatus` states the region anew, and a missing (or empty) member is that
    /// statement, never "unchanged".
    public let processedIn: RegionId?

    public init(available: Bool, failMode: ModerationFailMode, processedIn: RegionId? = nil) {
        self.available = available
        self.failMode = failMode
        // An empty string says the same as an absent member (protocol section 3.3).
        self.processedIn = (processedIn?.isEmpty == false) ? processedIn : nil
    }
}

/// What the views of a video track show for its moderation state (protocol section 4.8).
/// The rule is the same on every platform, so it lives here and not in the view code.
public struct ModerationCover: Equatable, Sendable {
    /// Blur the picture: the track is flagged with action `blur`.
    public let blurred: Bool
    /// Cover the picture with a placeholder, because the server sends no media for the track:
    /// it is flagged with action `block`, or it is `unavailable` while the fail mode in force
    /// for it is `closed`.
    public let placeholder: Bool

    public init(blurred: Bool, placeholder: Bool) {
        self.blurred = blurred
        self.placeholder = placeholder
    }

    /// - Parameters:
    ///   - state: the track's `Track.moderation`.
    ///   - action: the action in force while `state` is `.flagged`.
    ///   - trackFailMode: the `failMode` of the last `trackModerationStatus` for this track
    ///     since it last became unavailable (after a resume: `moderationFailMode` of the own
    ///     track), `nil` when there was none.
    ///   - roomFailMode: the `failMode` of the latest `moderationStatus` / `joined.moderation`.
    public static func of(
        state: TrackModerationState,
        action: ModerationAction?,
        trackFailMode: ModerationFailMode?,
        roomFailMode: ModerationFailMode
    ) -> ModerationCover {
        let blocked = state == .flagged && action == .block
        let withheld = state == .unavailable && (trackFailMode ?? roomFailMode) == .closed
        return ModerationCover(blurred: state == .flagged && action == .blur, placeholder: blocked || withheld)
    }
}

/// How media reaches the server. `relay` means through a TURN relay.
public enum ConnectionType: String, Sendable {
    case udp
    case tcp
    case relay
}

/// Coarse quality of a participant's connection. `lost` means no media is flowing.
public enum ConnectionQuality: String, Sendable {
    case excellent
    case good
    case poor
    case lost
}

/// Verbosity of the SDK log.
public enum LogLevel: Int, Sendable, Comparable {
    case debug = 0
    case info = 1
    case warn = 2
    case error = 3
    case silent = 4

    public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }
}

/// Lifecycle of a room: `connecting` -> `connected` <-> `reconnecting` -> `disconnected` (final).
public enum RoomState: String, Sendable {
    case connecting
    case connected
    case reconnecting
    case disconnected
}

/// Why a room ended. Aligned with the server's close reasons and the Web SDK.
public enum DisconnectReason: String, Sendable {
    case clientInitiated = "client_initiated"
    case kicked
    case roomClosed = "room_closed"
    case replaced
    case unauthorized
    case forbidden
    case rateLimited = "rate_limited"
    case regionAtCapacity = "region_at_capacity"
    case protocolError = "protocol_error"
    case serverRestart = "server_restart"
    case idleTimeout = "idle_timeout"
    case reconnectFailed = "reconnect_failed"
    case unknown
}

/// Highest quality wanted for a video subscription (protocol section 4.10).
public enum VideoQuality: String, Sendable, Codable {
    case low
    case medium
    case high
    case auto
}

/// One simulcast layer of a video track, lowest resolution first.
public struct TrackLayer: Equatable, Sendable, Codable {
    /// `q`, `h` or `f`: quarter, half and full resolution.
    public let rid: String
    public let width: Int?
    public let height: Int?

    public init(rid: String, width: Int?, height: Int?) {
        self.rid = rid
        self.width = width
        self.height = height
    }
}

/// What the connection token allows the local participant to do.
public struct ParticipantPermissions: Equatable, Sendable {
    public let canPublish: Bool
    public let canSubscribe: Bool
    public let sources: [TrackSource]
    /// May send messages (`Room.sendMessage`): the server offers messages for this session
    /// (`joined.data`) and the token does not forbid sending (`grants.message`).
    public let canSendMessages: Bool

    public init(canPublish: Bool, canSubscribe: Bool, sources: [TrackSource], canSendMessages: Bool = true) {
        self.canPublish = canPublish
        self.canSubscribe = canSubscribe
        self.sources = sources
        self.canSendMessages = canSendMessages
    }
}

/// The limits of the room and of this session, as the server stated them in the latest `joined`
/// (`joined.limits`, protocol section 3.3). Read-only; updated on every resume and rejoin. A
/// value is `nil` when the server did not state it.
public struct RoomLimits: Equatable, Sendable {
    /// Room class values of `maxResolution`.
    public static let audioOnly = "audio"
    public static let defaultResolution = "720p"

    /// Tracks this participant may publish at once.
    public let maxPublishTracks: Int?
    /// Tracks this participant may receive at once.
    public let maxSubscribeTracks: Int?
    /// Participants the room takes.
    public let maxParticipants: Int?
    /// Bitrate cap of a camera track, bits per second (0 in an audio-only room).
    public let maxCameraBitrate: Int?
    /// Bitrate cap of a screen share, bits per second (0 in an audio-only room).
    public let maxScreenBitrate: Int?
    /// Largest signaling message the server accepts, bytes.
    public let maxMessageBytes: Int?
    /// The room's maximum resolution (the class it was opened with, from the token's
    /// `maxResolution`): `"audio"`, `"720p"`, `"1080p"` or `"2160p"`; `"720p"` when the server
    /// did not say. Open-ended: treat unknown values as opaque. In an `"audio"` room video
    /// cannot be published.
    public let maxResolution: String

    /// True in an audio-only room (`maxResolution == "audio"`): publishing video fails with
    /// `forbidden`.
    public var isAudioOnly: Bool { maxResolution == RoomLimits.audioOnly }

    public init(
        maxPublishTracks: Int? = nil,
        maxSubscribeTracks: Int? = nil,
        maxParticipants: Int? = nil,
        maxCameraBitrate: Int? = nil,
        maxScreenBitrate: Int? = nil,
        maxMessageBytes: Int? = nil,
        maxResolution: String = RoomLimits.defaultResolution
    ) {
        self.maxPublishTracks = maxPublishTracks
        self.maxSubscribeTracks = maxSubscribeTracks
        self.maxParticipants = maxParticipants
        self.maxCameraBitrate = maxCameraBitrate
        self.maxScreenBitrate = maxScreenBitrate
        self.maxMessageBytes = maxMessageBytes
        self.maxResolution = maxResolution
    }

    public init(_ wire: WireLimits) {
        self.init(
            maxPublishTracks: wire.maxPublishTracks,
            maxSubscribeTracks: wire.maxSubscribeTracks,
            maxParticipants: wire.maxParticipants,
            maxCameraBitrate: wire.maxCameraBitrate,
            maxScreenBitrate: wire.maxScreenBitrate,
            maxMessageBytes: wire.maxMessageBytes,
            maxResolution: (wire.maxResolution?.isEmpty == false) ? wire.maxResolution! : RoomLimits.defaultResolution)
    }
}

/// Automatic reconnection policy. Delays grow exponentially with jitter.
public struct ReconnectPolicy: Equatable, Sendable {
    /// Attempts before giving up with `reconnect_failed`. Default 10. At the default the SDK also
    /// goes on after the tenth attempt until a minute after the server's resume window, counted
    /// from the drop, as the Web SDK does when `maxAttempts` is not set: a network that takes a
    /// while to come back still ends in a resumed or a new session. Any other value stops exactly there.
    public var maxAttempts: Int

    /// `maxAttempts` by default.
    public static let defaultMaxAttempts = 10
    /// How long the default policy goes on after the resume window has ended.
    static let pastWindowMs: Double = 60_000

    /// Whether attempt `attempt` (1-based) is past the policy (see `maxAttempts`).
    func exhausted(attempt: Int, elapsedMs: Double, resumeWindowMs: Int) -> Bool {
        if attempt <= maxAttempts { return false }
        if maxAttempts != Self.defaultMaxAttempts { return true }
        return elapsedMs >= Double(resumeWindowMs) + Self.pastWindowMs
    }
    /// Delay before the first attempt. Default 300.
    public var initialDelayMs: Int
    /// Upper bound for the delay between attempts. Default 5000.
    public var maxDelayMs: Int

    public init(maxAttempts: Int = ReconnectPolicy.defaultMaxAttempts, initialDelayMs: Int = 300, maxDelayMs: Int = 5000) {
        self.maxAttempts = max(0, maxAttempts)
        self.initialDelayMs = max(0, initialDelayMs)
        self.maxDelayMs = max(max(0, maxDelayMs), max(0, initialDelayMs))
    }
}

/// Normalized connection summary. Values are `nil` until measured.
public struct RoomStats: Equatable, Sendable {
    /// Round-trip time to the server.
    public let rttMs: Double?
    /// Fraction (0-1) of packets lost over the last few seconds, the worse of sending and receiving.
    public let packetLoss: Double?
    /// Total bitrate being sent, bits per second.
    public let bitrateUp: Int
    /// Total bitrate being received, bits per second.
    public let bitrateDown: Int
    public let connectionType: ConnectionType?
    /// When the summary was taken, milliseconds since the Unix epoch.
    public let timestamp: Double

    public init(rttMs: Double?, packetLoss: Double?, bitrateUp: Int, bitrateDown: Int, connectionType: ConnectionType?, timestamp: Double) {
        self.rttMs = rttMs
        self.packetLoss = packetLoss
        self.bitrateUp = bitrateUp
        self.bitrateDown = bitrateDown
        self.connectionType = connectionType
        self.timestamp = timestamp
    }
}
