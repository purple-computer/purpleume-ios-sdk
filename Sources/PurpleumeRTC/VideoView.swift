#if os(iOS)
import Foundation
import PurpleumeCore
import SwiftUI
import UIKit

/// Renders a video `Track`. Set `track` to start rendering and to `nil` to stop.
///
/// The view applies what moderation requires without further code:
/// - while the track is flagged with action `blur` (and `ConnectOptions.moderation.autoBlur`
///   is on), a `UIVisualEffectView` covers the video;
/// - while the server withholds the track (flagged with action `block`, or its moderation is
///   unavailable and the fail mode is `closed`), an opaque placeholder covers it, whatever
///   `autoBlur` says.
@MainActor
public final class VideoView: UIView {
    /// How the video fills the view.
    public enum Fit: Sendable {
        /// Fill the view, cropping if needed.
        case fill
        /// Show the whole frame, letterboxed.
        case fit
    }

    private let renderer = WebRTCRendererView()
    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
    private let placeholder = UIView()

    /// The track to render. Audio tracks are accepted and render nothing.
    public var track: Track? {
        didSet {
            guard oldValue !== track else { return }
            oldValue?.unregister(self)
            if let track = track, track.kind == .video {
                track.register(self)
                renderer.attach(track.mediaHandle)
            } else {
                track?.register(self)
                renderer.detach()
            }
            videoSize = .zero
            refreshOverlays()
        }
    }

    public var fit: Fit = .fill {
        didSet { renderer.setFill(fit == .fill) }
    }

    /// Mirror the picture horizontally. `nil` (default) mirrors the front camera's self-view only.
    public var mirrored: Bool? {
        didSet { refreshOverlays() }
    }

    /// Size of the frames being rendered, `.zero` until the first frame. With simulcast the
    /// size of a remote track changes while it plays.
    public private(set) var videoSize: CGSize = .zero

    /// Called on the main actor when `videoSize` changes.
    public var onVideoSizeChange: ((CGSize) -> Void)?

    /// Replace the opaque cover shown while the server withholds the track. The view is
    /// stretched over the video.
    public var placeholderContent: UIView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content = placeholderContent {
                content.frame = placeholder.bounds
                content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                placeholder.addSubview(content)
            }
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        clipsToBounds = true
        backgroundColor = .black
        for view in [renderer, blurView, placeholder] as [UIView] {
            view.frame = bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(view)
        }
        blurView.isHidden = true
        blurView.isUserInteractionEnabled = false
        placeholder.isHidden = true
        placeholder.backgroundColor = .darkGray
        placeholder.isUserInteractionEnabled = false
        renderer.onVideoSizeChange = { [weak self] size in
            guard let self = self else { return }
            self.videoSize = size
            self.onVideoSizeChange?(size)
        }
    }

    /// Bring blur, placeholder and mirroring in line with the track's state.
    func refreshOverlays() {
        blurView.isHidden = !(track?.isBlurred ?? false)
        placeholder.isHidden = !(track?.isWithheld ?? false)
        renderer.setMirrored(mirrored ?? (track?.isMirrored ?? false))
    }
}

/// SwiftUI wrapper of `VideoView`.
///
/// ```swift
/// TrackVideoView(track: publication.track)
///     .aspectRatio(16 / 9, contentMode: .fit)
/// ```
public struct TrackVideoView: UIViewRepresentable {
    private let track: Track?
    private let fit: VideoView.Fit
    private let mirrored: Bool?

    public init(track: Track?, fit: VideoView.Fit = .fill, mirrored: Bool? = nil) {
        self.track = track
        self.fit = fit
        self.mirrored = mirrored
    }

    public func makeUIView(context: Context) -> VideoView {
        let view = VideoView(frame: .zero)
        view.fit = fit
        view.mirrored = mirrored
        view.track = track
        return view
    }

    public func updateUIView(_ view: VideoView, context: Context) {
        view.fit = fit
        view.mirrored = mirrored
        if view.track !== track { view.track = track }
    }

    public static func dismantleUIView(_ view: VideoView, coordinator: Void) {
        // Stop rendering when SwiftUI drops the view, so the track holds no stale renderer.
        view.track = nil
    }
}
#endif
