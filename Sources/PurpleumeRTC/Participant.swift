#if os(iOS)
import Combine
import Foundation
import PurpleumeCore

/// Someone in the room. Use `isLocal` to tell `LocalParticipant` from `RemoteParticipant`.
@MainActor
public class Participant: ObservableObject, Identifiable {
    /// Server-assigned id of this participant session (`pa_...`). Changes when a reconnect
    /// could not resume.
    @Published public internal(set) var sid: String
    /// Your id for the participant, from the token. Unique within the room.
    @Published public internal(set) var identity: String
    /// Display name from the token, if any.
    @Published public internal(set) var name: String?
    /// Opaque metadata string from the token, if any.
    @Published public internal(set) var metadata: String?
    /// Latest connection quality. `.good` until the first measurement.
    @Published public internal(set) var connectionQuality: ConnectionQuality = .good

    /// True for the local participant.
    public var isLocal: Bool { false }

    init(sid: String, identity: String, name: String?, metadata: String?) {
        self.sid = sid
        self.identity = identity
        self.name = name
        self.metadata = metadata
    }
}

/// A participant other than you.
@MainActor
public final class RemoteParticipant: Participant {
    /// The participant's publications, keyed by track sid.
    @Published public internal(set) var publications: [String: RemoteTrackPublication] = [:]

    /// First publication with the given source, if any.
    public func getPublication(_ source: TrackSource) -> RemoteTrackPublication? {
        publications.values.first(where: { $0.source == source })
    }

    init(_ info: ParticipantInfo) {
        super.init(sid: info.sid, identity: info.identity, name: info.name, metadata: info.metadata)
    }
}

/// You. Obtained from `Room.localParticipant`.
///
/// All `publish*` methods throw `forbidden` when the token does not allow the source,
/// `notConnected` when the room is not connected, `limitExceeded` when a plan limit is hit,
/// and `timeout`.
@MainActor
public final class LocalParticipant: Participant {
    /// Your publications, keyed by track sid.
    @Published public internal(set) var publications: [String: LocalTrackPublication] = [:]
    /// What the token allows.
    @Published public internal(set) var permissions = ParticipantPermissions(canPublish: false, canSubscribe: false, sources: [], canSendMessages: false)
    /// True while video you publish is being analysed by moderation: it is enabled for you and
    /// `Room.moderationStatus` says it is available.
    @Published public internal(set) var videoModerated = false
    /// Why moderation that your project asked for is NOT applied to your video:
    /// `"remote_not_allowed"` (frames could only be analysed in another region and the project
    /// does not allow that), `"region_none"` (the region offers no moderation), or a value added
    /// later. `nil` when it is applied, or was never asked for. Tell the user when this is set.
    @Published public internal(set) var unmoderatedReason: String? = nil
    /// Which camera `publishCamera` is capturing, while the camera is published.
    @Published public internal(set) var cameraPosition: CameraPosition? = nil

    weak var room: Room?

    public override var isLocal: Bool { true }

    init() {
        super.init(sid: "", identity: "", name: nil, metadata: nil)
    }

    /// First publication with the given source, if any.
    public func getPublication(_ source: TrackSource) -> LocalTrackPublication? {
        publications.values.first(where: { $0.source == source })
    }

    private func requireRoom() throws -> Room {
        guard let room = room else { throw PurpleumeError(.notConnected, "the room is gone") }
        return room
    }

    /// Capture the camera and publish it. Prompts for permission if needed. The SDK owns the
    /// capture and stops it on unpublish or disconnect.
    ///
    /// - Throws: `PurpleumeError` `devicePermissionDenied`, `deviceNotFound` (also on the
    ///   simulator, which has no camera), `deviceInUse`, plus the common publish errors.
    @discardableResult
    public func publishCamera(_ options: CameraOptions = CameraOptions()) async throws -> LocalTrackPublication {
        try await requireRoom().publishCamera(options)
    }

    /// Capture the microphone and publish it. Prompts for permission if needed.
    ///
    /// - Throws: `PurpleumeError` `devicePermissionDenied`, `deviceInUse`, plus the common
    ///   publish errors.
    @discardableResult
    public func publishMicrophone(_ options: MicrophoneOptions = MicrophoneOptions()) async throws -> LocalTrackPublication {
        try await requireRoom().publishMicrophone(options)
    }

    /// Capture this app's screen with ReplayKit (video only) and publish it. Shows the system
    /// prompt. Only the app's own screens are captured, and only while it is in the foreground;
    /// sharing the whole device needs a Broadcast Upload Extension (not in this version).
    ///
    /// - Throws: `PurpleumeError` `devicePermissionDenied` when the user declines, `unsupported`
    ///   when screen recording is not available, plus the common publish errors.
    @discardableResult
    public func publishScreen(_ options: ScreenOptions = ScreenOptions()) async throws -> LocalTrackPublication {
        try await requireRoom().publishScreen(options)
    }

    /// Stop publishing one publication. Tracks the SDK captured are stopped.
    ///
    /// - Throws: `PurpleumeError` `notConnected`.
    public func unpublish(_ publication: LocalTrackPublication) async throws {
        try await requireRoom().unpublish(.sid(publication.sid), source: publication.source)
    }

    /// Stop publishing every publication with the given source. No-op when nothing matches.
    ///
    /// - Throws: `PurpleumeError` `notConnected`.
    public func unpublish(source: TrackSource) async throws {
        try await requireRoom().unpublish(.source(source), source: source)
    }

    /// Mute or unmute one publication. A muted track stays published but sends no media, and
    /// the camera or microphone indicator stays on. You can mute a track the server has muted
    /// (`mutedByServer`); it then stays muted when the server lifts its mute.
    ///
    /// - Throws: `PurpleumeError` `notConnected`; `forbidden` when unmuting a track the server
    ///   has muted (`LocalTrackPublication.mutedByServer`), and nothing changes.
    public func setMuted(_ publication: LocalTrackPublication, muted: Bool) async throws {
        try await requireRoom().setMuted(.sid(publication.sid), muted: muted)
    }

    /// Mute or unmute every publication with the given source. No-op when nothing matches.
    ///
    /// - Throws: `PurpleumeError` `notConnected`; `forbidden` when unmuting while the server
    ///   has muted one of them, and nothing changes.
    public func setMuted(source: TrackSource, muted: Bool) async throws {
        try await requireRoom().setMuted(.source(source), muted: muted)
    }

    /// Switch between the front and the back camera. The publication and its sid stay.
    ///
    /// - Throws: `PurpleumeError` `notConnected` when the camera is not published,
    ///   `deviceNotFound`, `deviceInUse`.
    public func switchCamera() async throws {
        try await requireRoom().switchCamera()
    }
}
#endif
