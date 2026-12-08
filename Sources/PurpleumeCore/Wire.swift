import Foundation

// Wire shapes of the signaling protocol v1 (docs/protocol.md).
//
// Decoding is deliberately forgiving (section 8): unknown fields are ignored by `Decodable`,
// enum-like strings are kept as `String` and interpreted by the caller, and everything the
// protocol marks optional (plus a few required fields the client can live without) is optional
// here. A message that still fails to decode is ignored, never fatal.

/// Timers of protocol section 5.1 that the client owns.
public enum ProtocolTimers {
    public static let openTimeoutMs = 10_000
    public static let joinTimeoutMs = 10_000
    public static let offerTimeoutMs = 10_000
}

// MARK: - Shared objects

/// `RTCIceServer` as sent by the server. Passed to the PeerConnection unmodified.
public struct WireIceServer: Codable, Equatable, Sendable {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    enum CodingKeys: String, CodingKey { case urls, username, credential }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The protocol says string[]; the W3C dictionary also allows a single string.
        if let many = try? c.decode([String].self, forKey: .urls) {
            urls = many
        } else {
            urls = [try c.decode(String.self, forKey: .urls)]
        }
        username = try c.decodeIfPresent(String.self, forKey: .username)
        credential = try c.decodeIfPresent(String.self, forKey: .credential)
    }
}

public struct WireTrack: Decodable, Equatable, Sendable {
    public let sid: String
    public let kind: String
    public let source: String
    public let muted: Bool?
    public let moderation: String?
    public let moderationAction: String?
    /// Present while `moderation` is `"paused"`.
    public let moderationPause: WireModerationPause?
    public let layers: [TrackLayer]?

    /// Kind and source as the SDK's enums; `nil` when either is unknown to this SDK version.
    public var typed: (kind: TrackKind, source: TrackSource)? {
        guard let k = TrackKind(rawValue: kind), let s = TrackSource(rawValue: source) else { return nil }
        return (k, s)
    }
}

/// One of the local participant's own tracks as a resumed `joined` states it
/// (`joined.participant.tracks`): the Track object plus what the messages missed while the
/// socket was down would have said. Only what the engine reconciles is decoded.
public struct WireOwnTrack: Decodable, Equatable, Sendable {
    public let sid: String
    public let muted: Bool?
    /// Present while `muted` is true: `"server"` (the publisher cannot unmute) or `"publisher"`.
    public let mutedBy: String?
    public let moderation: String?
    public let moderationAction: String?
    /// With `moderationFailMode`: why the track is not analysed. Open-ended.
    public let moderationReason: String?
    /// Present while the track is `"unavailable"` for a reason of its own: the fail mode in
    /// force for this track.
    public let moderationFailMode: String?
    /// Present while `moderation` is `"paused"`.
    public let moderationPause: WireModerationPause?
}

/// `Track.moderationPause`. Never fails to decode: a malformed member must not cost the track.
public struct WireModerationPause: Decodable, Equatable, Sendable {
    /// Open-ended: `"quota"`, `"review"`, or a value added later.
    public let reason: String?
    /// RFC 3339.
    public let resumesAt: String?

    enum CodingKeys: String, CodingKey { case reason, resumesAt }

    public init(reason: String?, resumesAt: String?) {
        self.reason = reason
        self.resumesAt = resumesAt
    }

    public init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        reason = try? c?.decode(String.self, forKey: .reason)
        resumesAt = try? c?.decode(String.self, forKey: .resumesAt)
    }
}

public struct WireParticipant: Decodable, Equatable, Sendable {
    public let sid: String
    public let identity: String
    public let name: String?
    public let metadata: String?
    public let tracks: [WireTrack]?
}

public struct WireGrants: Decodable, Equatable, Sendable {
    public let publish: Bool?
    public let subscribe: Bool?
    public let sources: [String]?
    public let message: Bool?

    enum CodingKeys: String, CodingKey { case publish, subscribe, sources, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        publish = try c.decodeIfPresent(Bool.self, forKey: .publish)
        subscribe = try c.decodeIfPresent(Bool.self, forKey: .subscribe)
        sources = try c.decodeIfPresent([String].self, forKey: .sources)
        // Nothing about messages may cost the whole `joined`.
        message = (try? c.decodeIfPresent(Bool.self, forKey: .message)) ?? nil
    }
}

/// `joined.data`: messages are available for this session (docs/data.md section 2). Never fails
/// to decode: nothing about messages may cost the whole `joined`.
public struct WireDataOffer: Decodable, Equatable, Sendable {
    /// Secret, like the resume token.
    public let ticket: String?
    public let maxPayloadBytes: Int?

    enum CodingKeys: String, CodingKey { case ticket, maxPayloadBytes }

    public init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        ticket = try? c?.decode(String.self, forKey: .ticket)
        maxPayloadBytes = try? c?.decode(Int.self, forKey: .maxPayloadBytes)
    }
}

public struct WireLimits: Decodable, Equatable, Sendable {
    public var maxPublishTracks: Int?
    public var maxSubscribeTracks: Int?
    public var maxParticipants: Int?
    public var maxCameraBitrate: Int?
    public var maxScreenBitrate: Int?
    public var maxMessageBytes: Int?
    /// The room's class: `"audio"`, `"720p"`, `"1080p"` or `"2160p"`. Absent means `"720p"`.
    public var maxResolution: String?

    public init() {}

    enum CodingKeys: String, CodingKey {
        case maxPublishTracks, maxSubscribeTracks, maxParticipants, maxCameraBitrate, maxScreenBitrate, maxMessageBytes, maxResolution
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxPublishTracks = try c.decodeIfPresent(Int.self, forKey: .maxPublishTracks)
        maxSubscribeTracks = try c.decodeIfPresent(Int.self, forKey: .maxSubscribeTracks)
        maxParticipants = try c.decodeIfPresent(Int.self, forKey: .maxParticipants)
        maxCameraBitrate = try c.decodeIfPresent(Int.self, forKey: .maxCameraBitrate)
        maxScreenBitrate = try c.decodeIfPresent(Int.self, forKey: .maxScreenBitrate)
        maxMessageBytes = try c.decodeIfPresent(Int.self, forKey: .maxMessageBytes)
        // Added later than the others: a value this SDK cannot read must not cost the `joined`.
        maxResolution = (try? c.decodeIfPresent(String.self, forKey: .maxResolution)) ?? nil
    }
}

/// An `RTCIceCandidateInit`.
public struct WireCandidate: Codable, Equatable, Sendable {
    public let candidate: String
    public let sdpMid: String?
    public let sdpMLineIndex: Int?
    public let usernameFragment: String?

    public init(candidate: String, sdpMid: String?, sdpMLineIndex: Int?, usernameFragment: String? = nil) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
        self.usernameFragment = usernameFragment
    }
}

// MARK: - Server -> client

public struct JoinedMessage: Decodable, Sendable {
    public struct LocalParticipant: Decodable, Sendable {
        public let sid: String
        public let identity: String
        public let name: String?
        public let metadata: String?
        public let grants: WireGrants?
        /// The current state of the participant's own tracks. Present exactly when `resumed`
        /// is true (possibly empty); `nil` on a fresh session and from a server that predates it.
        public let tracks: [WireOwnTrack]?

        enum CodingKeys: String, CodingKey { case sid, identity, name, metadata, grants, tracks }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sid = try c.decode(String.self, forKey: .sid)
            identity = try c.decode(String.self, forKey: .identity)
            name = try c.decodeIfPresent(String.self, forKey: .name)
            metadata = try c.decodeIfPresent(String.self, forKey: .metadata)
            grants = try c.decodeIfPresent(WireGrants.self, forKey: .grants)
            // A list this SDK version cannot read must not cost the whole `joined`.
            tracks = (try? c.decodeIfPresent([WireOwnTrack].self, forKey: .tracks)) ?? nil
        }
    }

    public struct RoomInfo: Decodable, Sendable {
        public let name: String
        public let sid: String
    }

    public struct Moderation: Decodable, Sendable {
        public let enabled: Bool?
        public let available: Bool?
        public let failMode: String?
        /// Region id where video frames are analysed right now.
        public let processedIn: String?
        /// Present only when moderation was asked for and is not applied (`enabled` is false):
        /// `"remote_not_allowed"`, `"region_none"`, or a value added later.
        public let unmoderatedReason: String?
    }

    public let resumed: Bool?
    public let participant: LocalParticipant
    public let room: RoomInfo
    public let region: String?
    public let iceServers: [WireIceServer]?
    public let participants: [WireParticipant]
    public let limits: WireLimits?
    public let resumeToken: String?
    public let resumeWindowMs: Int?
    public let pingIntervalMs: Int?
    public let moderation: Moderation?
    /// Absent: the server offers no messages for this session.
    public let data: WireDataOffer?
}

public struct AnswerMessage: Decodable, Sendable {
    public struct Publication: Decodable, Sendable {
        public let mid: String
        public let trackSid: String
    }

    public struct Rejected: Decodable, Sendable {
        public let mid: String
        public let code: String
        /// With `limit_exceeded`: `"publish_tracks"` or `"subscribe_tracks"`. Open-ended, and
        /// absent from a server that predates it.
        public let limit: String?
    }

    public let sdp: String
    public let publications: [Publication]?
    public let rejected: [Rejected]?
}

public struct ErrorMessage: Decodable, Equatable, Sendable {
    public let code: String
    public let message: String?
    public let fatal: Bool?
    /// Seconds. Present with `rate_limited`.
    public let retryAfter: Double?
    /// Which limit was hit (protocol section 5.3, "Limit identifiers"): `"room_participants"`,
    /// `"project_participants"`, `"region_capacity"`, ... Open-ended; `nil` when the server
    /// does not say.
    public let limit: String?
    /// Refines `code` where protocol section 5.3 says so.
    public let reason: String?

    public var asError: PurpleumeError {
        PurpleumeError.fromWire(code: code, message: message, retryAfter: retryAfter, reason: reason, limit: limit)
    }

    /// Stand-in for an `error` message that could not be decoded.
    static func undecodable(fatal: Bool) -> ErrorMessage {
        // No code: `asError` reports `unknown` with no `serverCode`.
        ErrorMessage(code: "", message: nil, fatal: fatal, retryAfter: nil, limit: nil, reason: nil)
    }
}

public struct CandidateMessage: Decodable, Sendable {
    public let candidate: WireCandidate
}

public struct NegotiateMessage: Decodable, Sendable {
    public let iceRestart: Bool?
    public let iceServers: [WireIceServer]?
    public let reason: String?
}

public struct ParticipantJoinedMessage: Decodable, Sendable {
    public let participant: WireParticipant
}

public struct ParticipantLeftMessage: Decodable, Sendable {
    public let participantSid: String
    public let reason: String?
}

public struct TrackPublishedMessage: Decodable, Sendable {
    public let participantSid: String
    public let track: WireTrack
}

public struct TrackUnpublishedMessage: Decodable, Sendable {
    public let participantSid: String?
    public let trackSid: String
}

public struct TrackMutedMessage: Decodable, Sendable {
    public let participantSid: String?
    public let trackSid: String
    public let muted: Bool
    public let by: String?
}

/// `subscriptionPaused` and `subscriptionResumed`.
public struct SubscriptionPauseMessage: Decodable, Sendable {
    public let mid: String
    public let trackSid: String?
    public let reason: String?
}

public struct ModerationMessage: Decodable, Sendable {
    public let trackSid: String
    public let participantSid: String?
    public let state: String
    public let category: String?
    public let action: String?
    public let incidentId: String?
    /// With `"paused"`: why. Open-ended.
    public let reason: String?
    /// With `"paused"`: when moderation resumes by itself (RFC 3339), if known.
    public let resumesAt: String?
}

public struct ModerationStatusMessage: Decodable, Sendable {
    public let available: Bool?
    public let failMode: String?
    public let processedIn: String?
}

/// One moderated video track stopped being analysed, or is analysed again, while the
/// moderation service as a whole is available.
public struct TrackModerationStatusMessage: Decodable, Sendable {
    public let trackSid: String
    public let participantSid: String?
    /// `"unavailable"`, `"clear"` or `"flagged"`.
    public let moderation: String
    /// With `"unavailable"`: why the track is not analysed. Open-ended.
    public let reason: String?
    public let failMode: String?
}

public struct KickedMessage: Decodable, Equatable, Sendable {
    public let reason: String
    public let message: String?
}

public struct ServerRestartMessage: Decodable, Sendable {
    public let graceMs: Double?
}

public struct PongMessage: Decodable, Sendable {
    public let ts: Double?
    public let serverTime: Double?
}

/// Any message from the server, before its type has been looked at.
public struct ServerMessage: Sendable {
    public let type: String
    public let replyTo: Int?
    private let data: Data

    private struct Envelope: Decodable {
        let type: String
        let replyTo: Int?

        enum CodingKeys: String, CodingKey { case type, replyTo }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            // A malformed replyTo must not make the whole message unreadable.
            replyTo = (try? c.decodeIfPresent(Int.self, forKey: .replyTo)) ?? nil
        }
    }

    /// Parse one text frame. Returns `nil` for anything that is not a JSON object with a string `type`.
    public static func parse(_ text: String) -> ServerMessage? {
        let data = Data(text.utf8)
        guard let env = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
        return ServerMessage(type: env.type, replyTo: env.replyTo, data: data)
    }

    /// Decode the message body as `T`; `nil` when it does not have that shape.
    public func decode<T: Decodable>(_ type: T.Type) -> T? {
        try? JSONDecoder().decode(type, from: data)
    }
}

// MARK: - Client -> server

/// A message the client sends. `id` is assigned by the signaling layer.
public protocol ClientMessage: Encodable, Sendable {
    var type: String { get }
    var id: Int? { get set }
}

public struct JoinRequest: ClientMessage {
    public struct Resume: Encodable, Equatable, Sendable {
        public let participantSid: String
        public let resumeToken: String

        public init(participantSid: String, resumeToken: String) {
            self.participantSid = participantSid
            self.resumeToken = resumeToken
        }
    }

    public struct Client: Encodable, Sendable {
        public let sdk: String
        public let version: String
        public let platform: String?
    }

    public let type = "join"
    public var id: Int?
    public let token: String
    public let resume: Resume?
    public let client: Client

    public init(token: String, resume: Resume?, platform: String?) {
        self.token = token
        self.resume = resume
        self.client = Client(sdk: "ios", version: purpleumeSDKVersion, platform: platform)
    }
}

public struct OfferRequest: ClientMessage {
    public struct Publication: Encodable, Equatable, Sendable {
        public let mid: String
        public let source: TrackSource
        /// Simulcast publications only.
        public let layers: [TrackLayer]?
    }

    public struct Subscription: Encodable, Equatable, Sendable {
        public let mid: String
        public let trackSid: String
        /// Video subscriptions only. Repeated in every offer: omitting it resets to `auto`.
        public let quality: VideoQuality?
    }

    public let type = "offer"
    public var id: Int?
    public let sdp: String
    public let publications: [Publication]
    public let subscriptions: [Subscription]
}

public struct CandidateRequest: ClientMessage {
    public let type = "candidate"
    public var id: Int?
    public let candidate: WireCandidate
}

public struct MuteRequest: ClientMessage {
    public let type = "mute"
    public var id: Int?
    public let trackSid: String
    public let muted: Bool
}

public struct SubscriptionQualityRequest: ClientMessage {
    public let type = "subscriptionQuality"
    public var id: Int?
    public let mid: String
    public let quality: VideoQuality
}

public struct LeaveRequest: ClientMessage {
    public let type = "leave"
    public var id: Int?
}

public struct PingRequest: ClientMessage {
    public let type = "ping"
    public var id: Int?
    public let ts: Double
}

enum WireEncoding {
    /// Encode a client message as one JSON text frame.
    static func encode<M: ClientMessage>(_ message: M) -> String? {
        let encoder = JSONEncoder()
        // SDP is full of slashes; escaping them only makes frames bigger.
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(message) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
