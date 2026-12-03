#if os(iOS)
import Foundation
import PurpleumeCore
import WebRTC

// The only public API that mentions WebRTC types. Everything else in the SDK's public surface
// is WebRTC-free, so most applications never need `import WebRTC`.

/// Access to the WebRTC objects behind the SDK, for custom capture and rendering.
public enum PurpleumeWebRTC {
    /// The factory every track published through this SDK must come from. Create custom
    /// sources and tracks with it (`videoSource()`, `videoTrack(with:trackId:)`, ...).
    public static var peerConnectionFactory: RTCPeerConnectionFactory { WebRTCRuntime.factory }
}

extension Track {
    /// The underlying WebRTC track, for custom rendering or processing. Renderers you add
    /// yourself are not covered by `autoBlur` or by the moderation placeholder.
    public var mediaStreamTrack: RTCMediaStreamTrack? {
        if let local = mediaHandle as? WebRTCLocalMedia { return local.rtcTrack }
        if let remote = mediaHandle as? WebRTCRemoteMedia { return remote.rtcTrack }
        return nil
    }
}

extension LocalParticipant {
    /// Publish a track you created yourself with `PurpleumeWebRTC.peerConnectionFactory`
    /// (a processed camera, a file, a game renderer, ...). You keep ownership: the SDK never
    /// stops it.
    ///
    /// - Throws: `PurpleumeError` `invalidRequest` when the track has ended or its kind does not
    ///   fit `source` (`microphone` is audio; `camera` and `screen` are video), plus the common
    ///   publish errors (`forbidden`, `notConnected`, `limitExceeded`, `timeout`).
    public func publish(
        track: RTCMediaStreamTrack,
        source: TrackSource,
        options: PublishTrackOptions = PublishTrackOptions()
    ) async throws -> LocalTrackPublication {
        guard let room = room else { throw PurpleumeError(.notConnected, "the room is gone") }
        return try await room.publishExternal(
            media: ExternalTrack.wrap(track), source: source, options: options)
    }
}
#endif
