#if os(iOS)
import Foundation
import PurpleumeCore

/// Something that happened in a room. Delivered through `Room.events` and `RoomDelegate`,
/// on the main actor, in order.
///
/// Cases and their payloads may gain members in minor versions: keep a `default` branch.
/// The names are those of the Web SDK's events; the two `audio...` cases exist on iOS only.
public enum RoomEvent: Sendable {
    /// A remote participant joined. Not fired for participants already present at connect.
    case participantJoined(participant: RemoteParticipant)
    /// A remote participant left. Their tracks were unpublished first. `reason` is the server's
    /// `participantLeft.reason`: `"left"`, `"kicked"`, `"banned"`, `"replaced"`, `"timeout"`,
    /// `"room_closed"`, `"account_suspended"`, `"moderation"`, `"server_restart"`,
    /// `"free_allowance_exhausted"`, or a value added later (treat unknown values like `"left"`).
    /// `nil` when the SDK found the participant gone itself, after a reconnect.
    case participantLeft(participant: RemoteParticipant, reason: String?)
    /// A publication appeared. Fires for local and remote publications.
    case trackPublished(participant: Participant, publication: TrackPublication)
    /// A publication went away.
    case trackUnpublished(participant: Participant, publication: TrackPublication)
    /// A remote track is ready to attach.
    case trackSubscribed(participant: RemoteParticipant, publication: RemoteTrackPublication, track: Track)
    /// A remote track stopped being received and was detached.
    case trackUnsubscribed(participant: RemoteParticipant, publication: RemoteTrackPublication, track: Track)
    /// A publication was muted or unmuted, by its publisher or by the server. Also fires
    /// after a resumed reconnect for a track of your own that the server muted or unmuted
    /// while the connection was down. Your own mute is never undone by a reconnect. For your
    /// own publications it also fires when who holds the mute changes (`mutedByServer`,
    /// `mutedByPublisher`) while `muted` stays the same.
    case trackMuted(participant: Participant, publication: TrackPublication, muted: Bool)
    /// The server stopped sending a subscribed track: the downlink cannot carry it. `reason` is
    /// `"bandwidth"` today.
    case trackPaused(participant: RemoteParticipant, publication: RemoteTrackPublication, reason: String)
    /// A paused track is being sent again. Not fired when the pause ends because the
    /// subscription ended.
    case trackResumed(participant: RemoteParticipant, publication: RemoteTrackPublication, reason: String)
    /// A video track was flagged, or a flag cleared. The participant may be you: your own
    /// tracks are moderated too.
    ///
    /// - `notify`: nothing else happens.
    /// - `blur`: with `autoBlur` (default) the SDK blurs every `VideoView` of the track while flagged.
    /// - `block`: the server stops forwarding the track while flagged; its `VideoView`s show
    ///   the placeholder.
    /// - `disconnect`: the server removes the participant.
    ///
    /// `incidentId` identifies the moderation incident on the server (`moderation.incidentId`,
    /// the same id as in webhooks and the REST API), when the server gave one.
    ///
    /// `state == .paused`: the account's moderation was paused (Free plan moderation minutes
    /// or free allowance used up, or the sign-up under review). The track is not analysed (fail
    /// mode `open`: it keeps flowing; `closed`: the server holds it back); the SDK shows no blur and no placeholder. `reason` is `"quota"` or
    /// `"review"` (open-ended: treat other values as opaque), `resumesAt` when it resumes by
    /// itself (with `"quota"`), and `publication.moderationPause` holds both. `state ==
    /// .resumed`: analysed again, `publication.moderation` is `.clear`. With `.paused` and
    /// `.resumed`, `category` is empty and `action` is `.notify`: ignore them. `reason` and
    /// `resumesAt` are `nil` for every other state.
    case moderation(participant: Participant, publication: TrackPublication, state: ModerationState, category: ModerationCategory, action: ModerationAction, incidentId: String?, reason: String?, resumesAt: Date?)
    /// One moderated video track stopped being analysed, or is analysed again, while moderation
    /// as a whole is available. With `moderation == .unavailable` and `failMode == .closed` the
    /// server withholds that track and its `VideoView`s show a placeholder. `reason` is
    /// open-ended (`"project_concurrency"`, `"node_concurrency"`, `"remote_not_allowed"`,
    /// `"region_none"`, `"unsupported_codec"`, ...). Also fires after a resumed reconnect
    /// for a track of your own whose status changed while the connection was down. With
    /// `moderation == .off` the track is no longer moderated (the project's moderation settings
    /// changed): any blur or placeholder is removed.
    case trackModerationStatus(participant: Participant, publication: TrackPublication, moderation: TrackModerationState, reason: String?, failMode: ModerationFailMode)
    /// Moderation became unavailable or recovered, or is processed in another region.
    case moderationStatus(ModerationStatus)
    /// The connection was lost and a reconnect attempt is starting. Fires once per attempt.
    case reconnecting(attempt: Int, delayMs: Int)
    /// The connection is back. `resumed == false`: the SDK had to join again; sids changed,
    /// local tracks were republished and subscriptions restored, and `trackUnpublished` /
    /// `trackPublished` / `trackSubscribed` fired accordingly.
    case reconnected(resumed: Bool)
    /// The room ended. Final; fires exactly once per room. When the server sent `kicked` before
    /// closing, `error.reason` is its reason (`"kicked"`, `"banned"`, `"moderation"`,
    /// `"room_closed"`, `"free_allowance_exhausted"`, ...) and `error.message` its message.
    case disconnected(reason: DisconnectReason, error: PurpleumeError?)
    /// A participant's connection quality changed.
    case connectionQuality(participant: Participant, quality: ConnectionQuality)
    /// The server throttled this client. The room stays connected.
    case rateLimited(retryAfterMs: Int?)
    /// A plan or project limit stopped an operation. The room stays connected. `limit` is the
    /// identifier the server named: `"publish_tracks"` or `"subscribe_tracks"` today. When the
    /// server names none: the limit the refused operation is subject to, or `"unknown"`.
    /// Treat unknown values as opaque. The error thrown by the refused call carries the same
    /// value in `PurpleumeError.limit`.
    case limitExceeded(limit: String, message: String)
    /// Call audio moved to another output (speaker, receiver, headphones, Bluetooth). iOS only.
    case audioRouteChanged(AudioRoute)
    /// Another audio session interrupted the call (phone call, Siri, alarm) or the interruption
    /// ended. iOS only.
    case audioInterruption(began: Bool)
}

/// A message that arrived (`Room.messages`).
public struct RoomMessage: Sendable {
    /// The text as it was sent.
    public let payload: String
    public let topic: String?
    /// Who sent it, as the server knows them. `nil`: your server sent it through the REST API.
    public let from: MessageSender?
    /// The sender, when they were in the room as it arrived.
    public let participant: RemoteParticipant?
    /// When the server accepted it.
    public let sentAt: Date
}

/// Receives the events of a room on the main actor. An alternative to iterating `Room.events`.
@MainActor
public protocol RoomDelegate: AnyObject {
    func room(_ room: Room, didReceive event: RoomEvent)
}
#endif
