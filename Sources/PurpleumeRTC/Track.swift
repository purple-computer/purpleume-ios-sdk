#if os(iOS)
import Combine
import Foundation
import PurpleumeCore
import UIKit

/// A playable media track: a local track you publish, or a remote track you are subscribed to.
///
/// Video is rendered by giving the track to a `VideoView` (UIKit) or a `TrackVideoView`
/// (SwiftUI). Remote audio needs no view: it plays through the call audio route as soon as the
/// track is subscribed.
@MainActor
public final class Track: Identifiable {
    /// Server-assigned track id (`tr_...`).
    public let sid: String
    public let kind: TrackKind
    public let source: TrackSource
    /// True for a track published by the local participant.
    public let isLocal: Bool
    /// The adapter's handle for the WebRTC track. See `mediaStreamTrack` in WebRTCInterop.swift.
    let mediaHandle: AnyObject

    private let views = NSHashTable<VideoView>.weakObjects()
    /// True while the SDK blurs the views of this track (moderation action `blur` with `autoBlur`).
    public private(set) var isBlurred = false
    /// True while the SDK covers the views of this track with a placeholder because the server
    /// withholds it: it is flagged with action `block`, or its moderation is unavailable and
    /// the fail mode in force for it is `closed`. Also true for your own track (the preview is
    /// covered: nobody else receives it).
    public private(set) var isWithheld = false
    /// True for the front camera's self-view, which is shown mirrored.
    private(set) var isMirrored = false
    /// Told when a view starts (`true`) or stops (`false`) rendering this track. Set by the room
    /// on remote video tracks, for adaptive stream.
    var onViewChange: ((Track, VideoView, Bool) -> Void)?

    init(sid: String, kind: TrackKind, source: TrackSource, isLocal: Bool, mediaHandle: AnyObject) {
        self.sid = sid
        self.kind = kind
        self.source = source
        self.isLocal = isLocal
        self.mediaHandle = mediaHandle
    }

    /// Views this track is currently rendered in.
    public var attachedViews: [VideoView] {
        views.allObjects
    }

    /// Render the track in `view`. Same as `view.track = track`. Attaching the same view twice
    /// is a no-op. Does nothing for audio tracks.
    public func attach(_ view: VideoView) {
        view.track = self
    }

    /// Stop rendering in `view`, or in every attached view when omitted, and remove any blur or
    /// placeholder the SDK applied. Views stay in the hierarchy. Returns the detached views.
    @discardableResult
    public func detach(_ view: VideoView? = nil) -> [VideoView] {
        let targets = view.map { v in views.contains(v) ? [v] : [] } ?? views.allObjects
        for target in targets where target.track === self {
            target.track = nil
        }
        return targets
    }

    // MARK: Called by VideoView and Room

    func register(_ view: VideoView) {
        guard !views.contains(view) else { return }
        views.add(view)
        onViewChange?(self, view, true)
    }

    func unregister(_ view: VideoView) {
        guard views.contains(view) else { return }
        views.remove(view)
        onViewChange?(self, view, false)
    }

    func setOverlays(blurred: Bool, withheld: Bool) {
        guard blurred != isBlurred || withheld != isWithheld else { return }
        isBlurred = blurred
        isWithheld = withheld
        for view in views.allObjects { view.refreshOverlays() }
    }

    func setMirrored(_ mirrored: Bool) {
        guard mirrored != isMirrored else { return }
        isMirrored = mirrored
        for view in views.allObjects { view.refreshOverlays() }
    }
}

/// A track a participant has announced to the room.
@MainActor
public class TrackPublication: ObservableObject, Identifiable {
    /// Server-assigned track id (`tr_...`). Stable across a resumed reconnect.
    public let sid: String
    public let kind: TrackKind
    public let source: TrackSource
    /// True while the publisher (or the server, through the REST API) has muted the track.
    @Published public internal(set) var muted: Bool
    /// Current moderation state of the track.
    @Published public internal(set) var moderation: TrackModerationState
    /// Why the account's moderation is paused and when it resumes, if known. Set exactly while
    /// `moderation` is `.paused`: the track is not analysed (fail mode `open`: it keeps flowing;
    /// `closed`: the server holds it back), and its views show no blur and no placeholder. What to do with such video is the application's choice.
    @Published public internal(set) var moderationPause: ModerationPause?
    /// The simulcast layers of a video track, lowest resolution first. `nil` for audio and for
    /// video sent as a single encoding. A hint: read the real size from `VideoView.videoSize`.
    @Published public internal(set) var layers: [TrackLayer]?
    /// The playable track, when there is one. Always set for a local publication; for a remote
    /// one from `trackSubscribed` until `trackUnsubscribed`.
    @Published public internal(set) var track: Track? = nil

    /// Action in force while flagged.
    var moderationAction: ModerationAction?
    /// Fail mode named by a `trackModerationStatus` for this track; `nil` means the room's.
    var trackFailMode: ModerationFailMode?

    init(_ info: PublicationInfo) {
        sid = info.sid
        kind = info.kind
        source = info.source
        muted = info.muted
        moderation = info.moderation
        moderationAction = info.moderationAction
        moderationPause = info.moderationPause
        layers = info.layers.isEmpty ? nil : info.layers
    }
}

/// A track published by the local participant. `track` is always set: use it for a self-view.
@MainActor
public final class LocalTrackPublication: TrackPublication {
    /// True while the server has muted the track (the REST API, for example a host muting a
    /// participant). Only the server can lift it: `setMuted(_:muted: false)` throws
    /// `forbidden` meanwhile. `muted` is true as well.
    @Published public internal(set) var mutedByServer: Bool
    /// True while you have muted the track yourself (`LocalParticipant.setMuted`; the SDK also
    /// mutes the camera for you while the app is in the background). Kept apart from
    /// `mutedByServer`: you can mute a track the server has muted, and it stays muted when the
    /// server lifts its mute. `muted` is `mutedByPublisher || mutedByServer`.
    @Published public internal(set) var mutedByPublisher: Bool

    override init(_ info: PublicationInfo) {
        mutedByServer = info.mutedByServer
        mutedByPublisher = info.mutedByPublisher
        super.init(info)
    }
}

/// A track published by a remote participant.
@MainActor
public final class RemoteTrackPublication: TrackPublication {
    /// True when subscribed, or when a subscription is being established.
    @Published public internal(set) var subscribed = false
    /// True while the server is not sending this subscribed track because the downlink cannot
    /// carry it (`trackPaused` / `trackResumed`). The subscription stays in place and audio
    /// keeps flowing; show a placeholder. Always false when not subscribed.
    @Published public internal(set) var paused = false
    /// The quality last asked for with `setQuality`. Default `.auto`.
    @Published public internal(set) var quality: VideoQuality = .auto
    /// The priority last set with `setPriority`. Default 0.
    @Published public internal(set) var priority = 0

    weak var room: Room?
    /// Identity of the publisher.
    let identity: String

    init(_ info: PublicationInfo, identity: String, room: Room) {
        self.identity = identity
        self.room = room
        super.init(info)
    }

    /// Start receiving the track. Returns the track once media can be attached; returns
    /// immediately when already subscribed.
    ///
    /// - Throws: `PurpleumeError` `forbidden` when the token does not grant subscribe,
    ///   `notConnected` when the room is not connected or the publication is gone, `timeout`.
    @discardableResult
    public func subscribe() async throws -> Track {
        guard let room = room else { throw PurpleumeError(.notConnected, "the room is gone") }
        return try await room.subscribe(self)
    }

    /// Stop receiving the track and detach it from all views. No-op when not subscribed.
    ///
    /// - Throws: `PurpleumeError` `notConnected`.
    public func unsubscribe() async throws {
        guard let room = room else { throw PurpleumeError(.notConnected, "the room is gone") }
        try await room.unsubscribe(self)
    }

    /// Cap the quality the server forwards for this track. Takes effect at the layer's next
    /// keyframe, without renegotiation, and is remembered across unsubscribe, subscribe and
    /// reconnection. May be called before subscribing. No effect on audio or on a track
    /// without simulcast layers. Never throws.
    public func setQuality(_ quality: VideoQuality) {
        self.quality = quality
        room?.setQuality(self, quality)
    }

    /// Set how important this track is when the downlink cannot carry everything: tracks with
    /// a higher number get bandwidth first, tracks with the same number in the order they were
    /// subscribed. Default 0. Screen shares always come first and audio is never held back,
    /// whatever the number. Remembered like the quality. Never throws.
    public func setPriority(_ priority: Int) {
        self.priority = priority
        room?.setPriority(self, priority)
    }
}
#endif
