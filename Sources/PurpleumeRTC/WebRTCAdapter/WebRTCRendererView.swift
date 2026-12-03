#if os(iOS)
import Foundation
import PurpleumeCore
import UIKit
import WebRTC

/// A Metal-backed view that renders one WebRTC video track. Internal: applications use `VideoView`.
@MainActor
final class WebRTCRendererView: UIView, RTCVideoViewDelegate {
    // [RTCMTLVideoView.h] RTCMTLVideoView : UIView <RTCVideoRenderer>
    private let metalView = RTCMTLVideoView(frame: .zero)
    private var attached: RTCVideoTrack?
    /// Called on the main thread when the size of the decoded frames changes. With simulcast
    /// the resolution of a remote track can change at any time (protocol section 4.10).
    var onVideoSizeChange: ((CGSize) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        metalView.frame = bounds
        metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // [RTCMTLVideoView.h] @property(nonatomic) UIViewContentMode videoContentMode
        metalView.videoContentMode = .scaleAspectFill
        // [RTCMTLVideoView.h] @property(nonatomic, weak) id<RTCVideoViewDelegate> delegate
        metalView.delegate = self
        addSubview(metalView)
    }

    func setFill(_ fill: Bool) {
        metalView.videoContentMode = fill ? .scaleAspectFill : .scaleAspectFit
    }

    func setMirrored(_ mirrored: Bool) {
        metalView.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    /// Render `media` (a local or remote video handle created by this SDK), replacing what was rendered before.
    func attach(_ media: AnyObject?) {
        let next: RTCVideoTrack?
        if let local = media as? WebRTCLocalMedia {
            next = local.rtcTrack as? RTCVideoTrack
        } else if let remote = media as? WebRTCRemoteMedia {
            next = remote.rtcTrack as? RTCVideoTrack
        } else {
            next = nil
        }
        if attached === next { return }
        // [RTCVideoTrack.h] - removeRenderer: / - addRenderer: (id<RTCVideoRenderer>)
        attached?.remove(metalView)
        attached = next
        next?.add(metalView)
    }

    func detach() {
        attach(nil)
    }

    // MARK: RTCVideoViewDelegate [RTCVideoRenderer.h]

    /// -videoView:didChangeVideoSize: — may arrive on a WebRTC thread.
    nonisolated func videoView(_ videoView: RTCVideoRenderer, didChangeVideoSize size: CGSize) {
        Task { @MainActor [weak self] in
            self?.onVideoSizeChange?(size)
        }
    }
}
#endif
