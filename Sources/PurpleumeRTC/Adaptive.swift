#if os(iOS)
import Foundation
import PurpleumeCore
import QuartzCore
import UIKit

/// A running adaptive stream (`Room.autoPrioritizeVisible`). It keeps running until `stop()`,
/// until the room calls `autoPrioritizeVisible` again, or until the room disconnects; dropping
/// the object does not stop it.
@MainActor
public final class AdaptiveStream {
    weak var room: Room?
    let controller: AdaptiveController
    private let watcher: ViewWatcher
    private var watched: [ObjectIdentifier: (sid: String, id: Int, stop: () -> Void)] = [:]
    private var nextId = 0
    /// Calls to the controller, in the order they were made.
    private var queue: Task<Void, Never>?
    /// False once stopped.
    public private(set) var isActive = true

    init(room: Room, options: AdaptiveStreamOptions, controller: AdaptiveController, watcher: ViewWatcher) {
        self.room = room
        self.controller = controller
        self.watcher = watcher
    }

    /// Stop adaptive stream: views are no longer watched, the subscription order and the
    /// qualities go back to what the application asked for. Calling it again does nothing.
    public func stop() {
        room?.stopAdaptive(self)
    }

    /// Start watching `view`, which shows the remote video track `track`.
    func watch(_ view: VideoView, of track: Track) {
        guard isActive, track.kind == .video, !track.isLocal else { return }
        let key = ObjectIdentifier(view)
        // A known key is a view released without being detached whose address came back (a live
        // view is only reported again after it was unwatched): start afresh, even for the same
        // track, so that the old watch's `onGone` cannot take the new view's entry away.
        if watched[key] != nil { unwatch(view) }
        nextId += 1
        let id = nextId
        let sid = track.sid
        let controller = self.controller
        enqueue { await controller.watch(sid: sid, view: id) }
        let stop = watcher.watch(view, visibleRatio: controller.visibleRatio, onChange: { [weak self] visible, height in
            self?.enqueue { await controller.report(sid: sid, view: id, visible: visible, heightPx: height) }
        }, onGone: { [weak self] in
            self?.forget(key, id: id)
        })
        watched[key] = (sid, id, stop)
    }

    /// The view was released without being detached: stop counting it, or its last state would
    /// stay in force. Only if the entry is still the same watch: a new view can reuse the address.
    private func forget(_ key: ObjectIdentifier, id: Int) {
        guard let known = watched[key], known.id == id else { return }
        watched[key] = nil
        let controller = self.controller
        enqueue { await controller.unwatch(sid: known.sid, view: id) }
    }

    func unwatch(_ view: VideoView) {
        guard let known = watched.removeValue(forKey: ObjectIdentifier(view)) else { return }
        known.stop()
        let controller = self.controller
        enqueue { await controller.unwatch(sid: known.sid, view: known.id) }
    }

    /// Hand every state to the engine again, after a new session.
    func resend() {
        let controller = self.controller
        enqueue { await controller.resendAll() }
    }

    private func enqueue(_ op: @escaping @Sendable () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await op()
        }
    }

    /// Stop watching. The controller gives every track back to the application's settings.
    func shutdown() async {
        guard isActive else { return }
        isActive = false
        for entry in watched.values { entry.stop() }
        watched.removeAll()
        await queue?.value
        await controller.stop()
    }
}

/// Watches views for adaptive stream.
@MainActor
protocol ViewWatcher {
    /// Report whether at least `visibleRatio` of `view` is on screen, and its height in physical
    /// pixels (`nil` while unknown), each time either changes, and call `onGone` once if the view
    /// is released while watched. Returns what stops the watching.
    func watch(_ view: UIView, visibleRatio: Double, onChange: @escaping (Bool, Int?) -> Void, onGone: @escaping () -> Void) -> () -> Void
}

/// Checks the watched views about ten times a second, while there are any: how much of each is
/// on screen (clipped by every parent that clips, scroll views included, and by the window) and
/// how high it is. Only changes are reported.
@MainActor
final class UIKitViewWatcher: ViewWatcher {
    static let shared = UIKitViewWatcher()

    private final class Entry {
        weak var view: UIView?
        let ratio: Double
        let onChange: (Bool, Int?) -> Void
        let onGone: () -> Void
        var laidOut = false
        var reported: (visible: Bool, height: Int?)?

        init(view: UIView, ratio: Double, onChange: @escaping (Bool, Int?) -> Void, onGone: @escaping () -> Void) {
            self.view = view
            self.ratio = ratio
            self.onChange = onChange
            self.onGone = onGone
        }
    }

    private var entries: [Int: Entry] = [:]
    private var nextId = 0
    private var link: CADisplayLink?

    func watch(_ view: UIView, visibleRatio: Double, onChange: @escaping (Bool, Int?) -> Void, onGone: @escaping () -> Void) -> () -> Void {
        nextId += 1
        let id = nextId
        let entry = Entry(view: view, ratio: visibleRatio, onChange: onChange, onGone: onGone)
        entries[id] = entry
        check(entry)
        startLink()
        return { [weak self] in
            self?.entries[id] = nil
            self?.stopLinkIfIdle()
        }
    }

    private func startLink() {
        guard link == nil else { return }
        let link = CADisplayLink(target: Ticker(self), selector: #selector(Ticker.tick))
        link.preferredFramesPerSecond = 10
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLinkIfIdle() {
        guard entries.isEmpty else { return }
        link?.invalidate()
        link = nil
    }

    fileprivate func tick() {
        for (id, entry) in entries {
            if entry.view == nil {
                entries[id] = nil
                entry.onGone()
                continue
            }
            check(entry)
        }
        stopLinkIfIdle()
    }

    private func check(_ entry: Entry) {
        guard let view = entry.view else { return }
        let size = view.bounds.size
        let window = view.window
        // Not laid out yet: saying "hidden" now would ask for the low layer on a guess.
        if window != nil && size.width > 0 && size.height > 0 { entry.laidOut = true }
        guard entry.laidOut else { return }
        let scale = view.traitCollection.displayScale > 0 ? view.traitCollection.displayScale : UIScreen.main.scale
        let height: Int? = size.height > 0 ? Int((size.height * scale).rounded()) : nil
        let visible = window.map { Self.isVisible(view, in: $0, ratio: entry.ratio) } ?? false
        if let last = entry.reported, last.visible == visible, last.height == height { return }
        entry.reported = (visible, height)
        entry.onChange(visible, height)
    }

    static func isVisible(_ view: UIView, in window: UIWindow, ratio: Double) -> Bool {
        guard !window.isHidden, window.windowScene?.activationState != .background else { return false }
        let full = view.bounds
        guard full.width > 0, full.height > 0 else { return false }
        var shown = view.convert(full, to: window)
        let area = shown.width * shown.height
        var current: UIView? = view
        while let v = current {
            if v.isHidden || v.alpha < 0.01 { return false }
            if v !== view, v.clipsToBounds {
                shown = shown.intersection(v.convert(v.bounds, to: window))
            }
            current = v.superview
        }
        shown = shown.intersection(window.bounds)
        if shown.isNull || shown.isEmpty { return false }
        return Double(shown.width * shown.height) >= ratio * Double(area)
    }

    /// CADisplayLink keeps its target; this breaks the cycle with the watcher.
    private final class Ticker: NSObject {
        weak var owner: UIKitViewWatcher?
        init(_ owner: UIKitViewWatcher) { self.owner = owner }
        @MainActor @objc func tick() {
            owner?.tick()
        }
    }
}
#endif
