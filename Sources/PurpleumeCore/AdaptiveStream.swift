import Foundation

// Adaptive stream (the Web SDK's `adaptive.ts`, the Android SDK's `internal/Adaptive.kt`): from
// the views a remote video track is shown in, decide whether anyone can see it and how large it
// is shown. This file only decides; the engine turns the decisions into subscription order and
// `subscriptionQuality` messages, and PurpleumeRTC watches the views.

/// Settings of adaptive stream. Out-of-range values are replaced by the defaults.
public struct AdaptiveStreamOptions: Sendable, Equatable {
    /// Views up to this many physical pixels high receive `low`. Default 240.
    public var lowMaxHeight: Int
    /// Views up to this many physical pixels high receive `medium`; above it nothing is capped.
    /// Default 480.
    public var mediumMaxHeight: Int
    /// Share of a view that has to be on screen for it to count as visible. Default 0.1.
    public var visibleRatio: Double
    /// Changes are collected for this long before they are sent. Default 200.
    public var debounceMs: Int

    public init(lowMaxHeight: Int = 240, mediumMaxHeight: Int = 480, visibleRatio: Double = 0.1, debounceMs: Int = 200) {
        self.lowMaxHeight = lowMaxHeight
        self.mediumMaxHeight = mediumMaxHeight
        self.visibleRatio = visibleRatio
        self.debounceMs = debounceMs
    }
}

/// `AdaptiveStreamOptions` with out-of-range values replaced by the defaults.
public struct AdaptiveSettings: Sendable, Equatable {
    public let lowMax: Int
    public let mediumMax: Int
    public let visibleRatio: Double
    public let debounceMs: Int

    public init(_ options: AdaptiveStreamOptions) {
        let low = options.lowMaxHeight > 0 ? options.lowMaxHeight : 240
        lowMax = low
        mediumMax = max(options.mediumMaxHeight > 0 ? options.mediumMaxHeight : 480, low)
        let ratio = options.visibleRatio
        visibleRatio = ratio > 0 && ratio.isFinite ? min(ratio, 1) : 0.1
        debounceMs = options.debounceMs >= 0 ? options.debounceMs : 200
    }
}

/// What one watched view showed the last time it was reported.
public struct ViewSight: Sendable, Equatable {
    public let visible: Bool
    /// Height in physical pixels, `nil` while unknown.
    public let heightPx: Int?

    public init(visible: Bool, heightPx: Int?) {
        self.visible = visible
        self.heightPx = heightPx
    }
}

/// What the watched views of one track call for.
public struct AdaptiveState: Sendable, Equatable {
    /// At least one view is on screen.
    public let visible: Bool
    /// Quality worth receiving for the size it is shown at.
    public let quality: VideoQuality

    public init(visible: Bool, quality: VideoQuality) {
        self.visible = visible
        self.quality = quality
    }
}

/// The state of one track from its watched views; `nil` when none is watched (adaptive stream
/// then has no say). A view that has not been reported yet counts as visible and of unknown
/// size, so nothing is held back on a guess.
public func adaptiveState(_ views: [ViewSight?], settings: AdaptiveSettings) -> AdaptiveState? {
    if views.isEmpty { return nil }
    var visible = false
    var tallest: Int? = 0
    for view in views {
        let sight = view ?? ViewSight(visible: true, heightPx: nil)
        guard sight.visible else { continue }
        visible = true
        // One visible view of unknown size is enough to ask for everything.
        if let h = sight.heightPx, let t = tallest { tallest = max(t, h) } else { tallest = nil }
    }
    if !visible { return AdaptiveState(visible: false, quality: .low) }
    guard let h = tallest else { return AdaptiveState(visible: true, quality: .auto) }
    if h <= settings.lowMax { return AdaptiveState(visible: true, quality: .low) }
    if h <= settings.mediumMax { return AdaptiveState(visible: true, quality: .medium) }
    return AdaptiveState(visible: true, quality: .auto)
}

private func rank(_ q: VideoQuality) -> Int {
    switch q {
    case .low: return 0
    case .medium: return 1
    case .high, .auto: return 2
    }
}

/// The lower of two qualities. `high` and `auto` select the same layer; the first argument wins a tie.
public func lowerQuality(_ a: VideoQuality, _ b: VideoQuality) -> VideoQuality {
    rank(b) < rank(a) ? b : a
}

/// Collects what the views of remote tracks show and hands over, at most once per `debounceMs`,
/// the tracks whose state changed (`nil`: adaptive stream has no say any more). Views are
/// identified by any number the caller chooses.
public actor AdaptiveController {
    private let settings: AdaptiveSettings
    private let scheduler: Scheduler
    private let apply: @Sendable ([String: AdaptiveState?]) async -> Void
    /// Views per track sid; `nil` until the view has been reported.
    private var views: [String: [Int: ViewSight?]] = [:]
    /// What `apply` was last given for each track, without the ones set back to `nil`.
    private var sent: [String: AdaptiveState] = [:]
    private var dirty: Set<String> = []
    private var flushTask: Task<Void, Never>?
    private var stopped = false

    public init(options: AdaptiveStreamOptions, scheduler: Scheduler, apply: @escaping @Sendable ([String: AdaptiveState?]) async -> Void) {
        settings = AdaptiveSettings(options)
        self.scheduler = scheduler
        self.apply = apply
    }

    /// The share of a view that has to be on screen, for the watcher.
    public nonisolated var visibleRatio: Double { settings.visibleRatio }

    /// Start counting `view` for the track `sid`. Until it is reported it counts as visible and
    /// of unknown size.
    public func watch(sid: String, view: Int) {
        guard !stopped, views[sid]?[view] == nil else { return }
        views[sid, default: [:]][view] = .some(nil)
        changed(sid)
    }

    /// Stop counting `view`. A track without views has no say any more.
    public func unwatch(sid: String, view: Int) {
        guard !stopped, views[sid]?[view] != nil else { return }
        views[sid]?[view] = nil
        if views[sid]?.isEmpty == true { views[sid] = nil }
        changed(sid)
    }

    /// What `view` shows now.
    public func report(sid: String, view: Int, visible: Bool, heightPx: Int?) {
        guard !stopped, let known = views[sid]?[view] else { return }
        let sight = ViewSight(visible: visible, heightPx: heightPx)
        if known == sight { return }
        views[sid]?[view] = .some(sight)
        changed(sid)
    }

    /// Hand over every state again, for example to a new session.
    public func resendAll() async {
        guard !stopped, !sent.isEmpty else { return }
        await apply(sent.mapValues { Optional($0) })
    }

    /// Stop for good: every track that had a state gets `nil`.
    public func stop() async {
        guard !stopped else { return }
        stopped = true
        flushTask?.cancel()
        flushTask = nil
        views = [:]
        let cleared = sent.mapValues { _ in AdaptiveState?.none }
        sent = [:]
        if !cleared.isEmpty { await apply(cleared) }
    }

    private func changed(_ sid: String) {
        dirty.insert(sid)
        guard flushTask == nil else { return }
        let delay = settings.debounceMs
        flushTask = Task { [scheduler] in
            if delay > 0 {
                do { try await scheduler.sleep(ms: delay, tag: .adaptiveDebounce) } catch { return }
            }
            await self.flush()
        }
    }

    private func flush() async {
        flushTask = nil
        guard !stopped else { return }
        var changes: [String: AdaptiveState?] = [:]
        for sid in dirty {
            let state = views[sid].flatMap { adaptiveState(Array($0.values), settings: settings) }
            if state == sent[sid] { continue }
            changes[sid] = .some(state)
            sent[sid] = state
        }
        dirty = []
        if !changes.isEmpty { await apply(changes) }
    }
}
