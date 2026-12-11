#if os(iOS)
import Foundation

// The vocabulary (TrackSource, PurpleumeError, DisconnectReason, RoomStats, ...) lives in
// PurpleumeCore and is re-exported, so `import PurpleumeRTC` is all an app needs.
@_exported import PurpleumeCore

/// Client-side moderation behaviour.
public struct ModerationOptions: Sendable {
    /// Blur `VideoView`s while their track is flagged with action `blur`, and remove the blur
    /// when it clears. Default true. Set to false to render flagged tracks yourself from the
    /// `moderation` event.
    ///
    /// This controls the blur only. The placeholder of a track the server withholds (flagged
    /// with action `block`, or `unavailable` while the fail mode is `closed`) is always shown,
    /// on remote views and on your own preview alike. `block` and `disconnect` are enforced by
    /// the server regardless.
    public var autoBlur: Bool

    public init(autoBlur: Bool = true) {
        self.autoBlur = autoBlur
    }
}

/// How the SDK configures `AVAudioSession`.
public struct AudioOptions: Sendable {
    public enum Mode: Sendable {
        /// `AVAudioSession.Mode.voiceChat`: tuned for voice, receiver by default.
        case voiceChat
        /// `AVAudioSession.Mode.videoChat`: tuned for video calls, speaker by default.
        case videoChat
    }

    /// Let the SDK configure and activate the audio session (`playAndRecord`). Default true.
    /// Set to false when the app manages `AVAudioSession` itself (for example with CallKit). The
    /// SDK then keeps the app's category options and mode when WebRTC starts the microphone or
    /// playout, as long as the category is `playAndRecord` (with another category WebRTC switches
    /// to `playAndRecord`, which recording needs). Configure the session before `Room.connect`, or
    /// at the latest before `publishMicrophone`.
    public var manageSession: Bool
    public var mode: Mode
    /// Route to the built-in speaker when no headset is connected. Default true.
    public var defaultToSpeaker: Bool
    /// Allow Bluetooth headsets (HFP) and A2DP output. Default true.
    public var allowBluetooth: Bool

    public init(manageSession: Bool = true, mode: Mode = .videoChat, defaultToSpeaker: Bool = true, allowBluetooth: Bool = true) {
        self.manageSession = manageSession
        self.mode = mode
        self.defaultToSpeaker = defaultToSpeaker
        self.allowBluetooth = allowBluetooth
    }
}

/// Options for `Room.connect`.
public struct ConnectOptions: Sendable {
    /// Override the server URL. By default it is derived from the token's region. Meant for
    /// local development and proxies; the token's region must still match the server.
    public var rtcUrl: String?
    /// Subscribe to every remote track as it is published. Default true. With false, call
    /// `RemoteTrackPublication.subscribe()` yourself.
    public var autoSubscribe: Bool
    /// Called when the SDK needs a fresh connection token: on reconnection after the original
    /// token has expired, and after a server restart. Return a token for the same room and
    /// identity (fetch it from your server). Without it, a session that outlives its token
    /// cannot reconnect and ends with `unauthorized`.
    public var tokenProvider: (@Sendable () async throws -> String)?
    /// Reconnection policy, or `nil` to disable reconnection. Default: enabled with the
    /// `ReconnectPolicy` defaults (10 attempts, 300 ms, 5000 ms).
    public var reconnect: ReconnectPolicy?
    /// Client-side moderation behaviour. Default `autoBlur: true`.
    public var moderation: ModerationOptions
    /// Audio session handling.
    public var audio: AudioOptions
    /// Verbosity of the SDK log. Default `.warn`. Tokens and SDP are never logged at any level.
    public var logLevel: LogLevel
    /// Where log lines go. Default: `print`.
    public var logSink: (@Sendable (LogLevel, String) -> Void)?
    /// Choose the node to connect to among the region's edges and cores. Default `.auto`.
    ///
    /// Users normally connect through an edge; the cores (Fremont, Amsterdam) are a cover for
    /// when no edge can be used. Edges accept the same token and speak the same protocol. With
    /// `.auto`, before connecting the SDK looks up the region (`listRegions`) and measures the
    /// round-trip time to each edge and each core in parallel, for at most about 1.5 s. It
    /// connects to the edge with the best score (median round-trip time plus 0.5 ms per percent
    /// of reported load), avoiding edges at 90 % load or more. When several edges share a location
    /// (`EdgeInfo.pop`), it takes the location with the best score and, inside it, the edge the
    /// token's room is placed on, so that every participant of a room meets on the same edge
    /// (without a room name, the best score there too). Only when no edge answers does it
    /// connect to the core with the lowest round-trip time; without cores (older servers) or when
    /// none answers either, to the region's URL (`rtcUrl`, else the one derived from the token).
    /// When an endpoint cannot be reached or is unavailable before the room is joined, the next
    /// one is tried: the other edges, then the cores, then the region's URL. A lookup that fails
    /// means the region's URL. When an edge is chosen, the measurements are remembered for about
    /// a minute per region.
    ///
    /// A room connected through an edge stays on it: when the room moves between cores, the edge
    /// follows it and the connection is kept. A room connected to a core directly chooses again
    /// and joins as a new session when that connection is lost.
    ///
    /// `.off` always connects to the region's URL. An explicit `rtcUrl` wins over both.
    /// `Room.connectionInfo` says where the room went.
    public var edge: EdgeMode
    /// REST API base URL used to look up edges (`edge: .auto`). Default `https://api.purpleume.com`.
    public var apiUrl: String
    /// Send and receive small text messages (`Room.sendMessage`, `Room.messages`). They use a
    /// connection of their own, opened after joining and only with this option; whatever happens
    /// to it, the call goes on. Default false.
    public var messages: Bool
    /// Turn on adaptive stream as soon as the room is joined, as `Room.autoPrioritizeVisible`
    /// does. Default `nil`: off.
    public var adaptiveStream: AdaptiveStreamOptions?

    public init(
        rtcUrl: String? = nil,
        autoSubscribe: Bool = true,
        tokenProvider: (@Sendable () async throws -> String)? = nil,
        reconnect: ReconnectPolicy? = ReconnectPolicy(),
        moderation: ModerationOptions = ModerationOptions(),
        audio: AudioOptions = AudioOptions(),
        logLevel: LogLevel = .warn,
        logSink: (@Sendable (LogLevel, String) -> Void)? = nil,
        edge: EdgeMode = .auto,
        apiUrl: String = purpleumeDefaultAPIURL,
        messages: Bool = false,
        adaptiveStream: AdaptiveStreamOptions? = nil
    ) {
        self.adaptiveStream = adaptiveStream
        self.edge = edge
        self.apiUrl = apiUrl
        self.messages = messages
        self.rtcUrl = rtcUrl
        self.autoSubscribe = autoSubscribe
        self.tokenProvider = tokenProvider
        self.reconnect = reconnect
        self.moderation = moderation
        self.audio = audio
        self.logLevel = logLevel
        self.logSink = logSink
    }
}

/// Which camera to capture.
public enum CameraPosition: Sendable {
    case front
    case back
}

/// Options for `LocalParticipant.publishCamera`.
public struct CameraOptions: Sendable {
    /// Front or back camera. Default front.
    public var position: CameraPosition
    /// Ideal capture width in pixels (landscape). Default 1280.
    public var width: Int
    /// Ideal capture height in pixels (landscape). Default 720.
    public var height: Int
    /// Ideal capture frame rate. Default 30.
    public var frameRate: Int
    /// Upper bound for the encoded bitrate of the whole publication, bits per second.
    /// Default: chosen from the resolution, never above the server's limit.
    public var maxBitrate: Int?
    /// Send up to three simulcast layers (rids `q`, `h`, `f`) so that each subscriber can be
    /// given a resolution that fits its downlink. Default true.
    public var simulcast: Bool

    public init(position: CameraPosition = .front, width: Int = 1280, height: Int = 720, frameRate: Int = 30, maxBitrate: Int? = nil, simulcast: Bool = true) {
        self.position = position
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.maxBitrate = maxBitrate
        self.simulcast = simulcast
    }
}

/// Options for `LocalParticipant.publishMicrophone`.
public struct MicrophoneOptions: Sendable {
    public var echoCancellation: Bool
    public var noiseSuppression: Bool
    public var autoGainControl: Bool

    public init(echoCancellation: Bool = true, noiseSuppression: Bool = true, autoGainControl: Bool = true) {
        self.echoCancellation = echoCancellation
        self.noiseSuppression = noiseSuppression
        self.autoGainControl = autoGainControl
    }
}

/// Options for `LocalParticipant.publishScreen`.
public struct ScreenOptions: Sendable {
    /// Ideal capture frame rate. Default 15.
    public var frameRate: Int
    /// Upper bound for the encoded bitrate, bits per second. Default: chosen from the resolution.
    public var maxBitrate: Int?

    public init(frameRate: Int = 15, maxBitrate: Int? = nil) {
        self.frameRate = frameRate
        self.maxBitrate = maxBitrate
    }
}

/// Options for publishing a track the application created itself.
public struct PublishTrackOptions: Sendable {
    /// Upper bound for the encoded bitrate of a video track (`camera` or `screen`), bits per
    /// second. Default: chosen by the SDK. Ignored for a `microphone` track: audio is sent at
    /// the bitrate the Opus encoder chooses.
    public var maxBitrate: Int?
    /// Frame size of a video track, when known. Needed for simulcast.
    public var width: Int
    public var height: Int
    /// Send simulcast layers. Only honoured for `camera` with a known frame size. Default false.
    public var simulcast: Bool

    public init(maxBitrate: Int? = nil, width: Int = 0, height: Int = 0, simulcast: Bool = false) {
        self.maxBitrate = maxBitrate
        self.width = width
        self.height = height
        self.simulcast = simulcast
    }
}
#endif
