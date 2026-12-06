@testable import PurpleumeCore
import XCTest

/// Adaptive stream: the rules of the Web SDK (`sdk/js/src/adaptive.ts`) and the scenarios of the
/// Android SDK's `AdaptiveTest`, ported.
final class AdaptiveRuleTests: XCTestCase {
    func testDecidesLikeTheWebSDK() {
        let s = AdaptiveSettings(AdaptiveStreamOptions())
        XCTAssertNil(adaptiveState([], settings: s))
        XCTAssertEqual(adaptiveState([ViewSight(visible: false, heightPx: 1080)], settings: s), AdaptiveState(visible: false, quality: .low))
        XCTAssertEqual(adaptiveState([ViewSight(visible: true, heightPx: 240), ViewSight(visible: false, heightPx: 1080)], settings: s),
                       AdaptiveState(visible: true, quality: .low))
        XCTAssertEqual(adaptiveState([ViewSight(visible: true, heightPx: 241)], settings: s), AdaptiveState(visible: true, quality: .medium))
        XCTAssertEqual(adaptiveState([ViewSight(visible: true, heightPx: 481)], settings: s), AdaptiveState(visible: true, quality: .auto))
        XCTAssertEqual(adaptiveState([ViewSight(visible: true, heightPx: 100), ViewSight(visible: true, heightPx: nil)], settings: s),
                       AdaptiveState(visible: true, quality: .auto))
        // A view not reported yet counts as visible and of unknown size.
        XCTAssertEqual(adaptiveState([nil, ViewSight(visible: false, heightPx: 100)], settings: s), AdaptiveState(visible: true, quality: .auto))

        // Out-of-range options fall back to the defaults; medium is never below low.
        let odd = AdaptiveSettings(AdaptiveStreamOptions(lowMaxHeight: 0, mediumMaxHeight: 100, visibleRatio: 7, debounceMs: -1))
        XCTAssertEqual(odd.lowMax, 240)
        XCTAssertEqual(odd.mediumMax, 240)
        XCTAssertEqual(odd.visibleRatio, 1)
        XCTAssertEqual(odd.debounceMs, 200)
        XCTAssertEqual(AdaptiveSettings(AdaptiveStreamOptions(visibleRatio: .nan)).visibleRatio, 0.1)

        XCTAssertEqual(lowerQuality(.auto, .low), .low)
        XCTAssertEqual(lowerQuality(.high, .auto), .high)
        XCTAssertEqual(lowerQuality(.medium, .high), .medium)
    }
}

/// What an `AdaptiveController` handed over.
private final class Applied: @unchecked Sendable {
    private let lock = NSLock()
    private var _batches: [[String: AdaptiveState?]] = []
    var batches: [[String: AdaptiveState?]] { lock.lock(); defer { lock.unlock() }; return _batches }
    func add(_ b: [String: AdaptiveState?]) { lock.lock(); _batches.append(b); lock.unlock() }
}

final class AdaptiveControllerTests: XCTestCase {
    func testDebouncesAndHandsOverOnlyChanges() async throws {
        let clock = ManualScheduler()
        let applied = Applied()
        let c = AdaptiveController(options: AdaptiveStreamOptions(debounceMs: 100), scheduler: clock) { applied.add($0) }
        await c.watch(sid: "tr_a", view: 1)
        await c.watch(sid: "tr_b", view: 2)
        // Nothing is assumed before the platform reports: an unreported view asks for everything.
        await clock.fireWhenPending(.adaptiveDebounce)
        await waitUntil("first flush") { applied.batches.count == 1 }
        XCTAssertEqual(applied.batches[0], ["tr_a": AdaptiveState(visible: true, quality: .auto), "tr_b": AdaptiveState(visible: true, quality: .auto)])

        await c.report(sid: "tr_a", view: 1, visible: true, heightPx: 600)
        await c.report(sid: "tr_b", view: 2, visible: false, heightPx: 300)
        let delay = await clock.fireWhenPending(.adaptiveDebounce)
        XCTAssertEqual(delay, 100)
        await waitUntil("second flush") { applied.batches.count == 2 }
        // tr_a is still `auto` and visible: only tr_b changed.
        XCTAssertEqual(applied.batches[1], ["tr_b": AdaptiveState(visible: false, quality: .low)])

        // The same report again changes nothing and starts no timer.
        await c.report(sid: "tr_b", view: 2, visible: false, heightPx: 300)
        XCTAssertTrue(clock.pending(.adaptiveDebounce).isEmpty)

        // The last view gone: no say any more.
        await c.unwatch(sid: "tr_b", view: 2)
        await clock.fireWhenPending(.adaptiveDebounce)
        await waitUntil("third flush") { applied.batches.count == 3 }
        XCTAssertEqual(applied.batches[2], ["tr_b": AdaptiveState?.none])

        // Everything again, then stopped: what had a state gets nil, and later calls do nothing.
        await c.resendAll()
        XCTAssertEqual(applied.batches[3], ["tr_a": AdaptiveState(visible: true, quality: .auto)])
        await c.stop()
        XCTAssertEqual(applied.batches[4], ["tr_a": AdaptiveState?.none])
        await c.watch(sid: "tr_c", view: 3)
        await c.stop()
        XCTAssertEqual(applied.batches.count, 5)
        XCTAssertTrue(clock.pending(.adaptiveDebounce).isEmpty)
    }

    func testTallestVisibleViewOfATrackDecides() async throws {
        let clock = ManualScheduler()
        let applied = Applied()
        let c = AdaptiveController(options: AdaptiveStreamOptions(debounceMs: 0), scheduler: clock) { applied.add($0) }
        await c.watch(sid: "tr_a", view: 1)
        await c.watch(sid: "tr_a", view: 2)
        await c.report(sid: "tr_a", view: 1, visible: true, heightPx: 100)
        await c.report(sid: "tr_a", view: 2, visible: true, heightPx: 800)
        await waitUntil("auto") { applied.batches.last == ["tr_a": AdaptiveState(visible: true, quality: .auto)] }
        await c.report(sid: "tr_a", view: 2, visible: false, heightPx: 800)
        await waitUntil("low") { applied.batches.last == ["tr_a": AdaptiveState(visible: true, quality: .low)] }
        await c.report(sid: "tr_a", view: 1, visible: true, heightPx: 300)
        await waitUntil("medium") { applied.batches.last == ["tr_a": AdaptiveState(visible: true, quality: .medium)] }
        // A report for a view that is not watched is ignored.
        let count = applied.batches.count
        await c.report(sid: "tr_a", view: 9, visible: false, heightPx: 1)
        await c.report(sid: "tr_x", view: 1, visible: false, heightPx: 1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(applied.batches.count, count)
    }
}

final class AdaptiveEngineTests: EngineTestCase {
    private let three = [
        Fixture.participant("pa_7", "user-7", tracks: [Fixture.track("tr_a")]),
        Fixture.participant("pa_8", "user-8", tracks: [Fixture.track("tr_b")]),
        Fixture.participant("pa_9", "user-9", tracks: [Fixture.track("tr_c")]),
    ]

    private func qualities(_ t: FakeTransport, from: Int = 0) -> [String] {
        t.sent("subscriptionQuality").dropFirst(from).map { "\($0["mid"] as? String ?? "?"):\($0["quality"] as? String ?? "?")" }
    }

    private func mids(_ offer: [String: Any]) -> [String: String] {
        var m: [String: String] = [:]
        for e in offer.entries("subscriptions") {
            if let sid = e["trackSid"] as? String, let mid = e["mid"] as? String { m[sid] = mid }
        }
        return m
    }

    private func subscriptions(_ offer: [String: Any]) -> [String] {
        offer.entries("subscriptions").map { "\($0["trackSid"] as? String ?? "?"):\($0["quality"] as? String ?? "-")" }
    }

    func testPutsVisibleTracksFirstAndAsksForLowForHiddenAndSmallViews() async throws {
        let t = try await connect(participants: three)
        let first = try await answer(t, 0)
        await events.wait("trackSubscribed", count: 3)
        XCTAssertEqual(subscriptions(first), ["tr_a:auto", "tr_b:auto", "tr_c:auto"])
        let mid = mids(first)

        await engine.setAdaptive([
            "tr_a": AdaptiveState(visible: true, quality: .auto),
            "tr_b": AdaptiveState(visible: false, quality: .low),
            "tr_c": AdaptiveState(visible: true, quality: .low),
        ])
        XCTAssertEqual(Set(qualities(t)), ["\(mid["tr_b"]!):low", "\(mid["tr_c"]!):low"])
        // One offer for the new order: visible first, hidden last; the qualities are restated.
        let second = try await answer(t, 1)
        XCTAssertEqual(subscriptions(second), ["tr_a:auto", "tr_c:low", "tr_b:low"])
        XCTAssertEqual(t.sent("subscriptionQuality").count, 2, "the answer needs no message: the offer said it")

        // Grown to medium size: a message, no offer (the order is the same).
        await engine.setAdaptive(["tr_c": AdaptiveState(visible: true, quality: .medium)])
        XCTAssertEqual(qualities(t, from: 2), ["\(mid["tr_c"]!):medium"])
        // The application's own request is untouched.
        XCTAssertEqual(events.count("subscriptionState(tr_c,true,medium,0)"), 0)

        // On screen again, large: no cap, and back in subscription order.
        await engine.setAdaptive(["tr_b": AdaptiveState(visible: true, quality: .auto)])
        XCTAssertEqual(qualities(t, from: 3), ["\(mid["tr_b"]!):auto"])
        let third = try await answer(t, 2)
        XCTAssertEqual(subscriptions(third), ["tr_a:auto", "tr_b:auto", "tr_c:medium"])

        // No say any more: everything back to what the application asked for.
        await engine.setAdaptive(["tr_c": AdaptiveState?.none, "tr_nope": AdaptiveState(visible: false, quality: .low)])
        XCTAssertEqual(qualities(t, from: 4), ["\(mid["tr_c"]!):auto"])
        XCTAssertEqual(t.sent("offer").count, 3)
    }

    func testRequestsTheLowerOfTheApplicationQualityAndTheAdaptiveOneAndLetsPriorityWin() async throws {
        let t = try await connect(participants: three)
        let first = try await answer(t, 0)
        await events.wait("trackSubscribed", count: 3)
        let mid = mids(first)
        await engine.setAdaptive([
            "tr_a": AdaptiveState(visible: true, quality: .medium),
            "tr_b": AdaptiveState(visible: false, quality: .low),
        ])
        XCTAssertEqual(Set(qualities(t)), ["\(mid["tr_a"]!):medium", "\(mid["tr_b"]!):low"])
        _ = try await answer(t, 1)
        await engine.setQuality(trackSid: "tr_a", quality: .low)
        XCTAssertEqual(qualities(t, from: 2), ["\(mid["tr_a"]!):low"])
        // Raising the application's cap does not go above what the size calls for.
        await engine.setQuality(trackSid: "tr_a", quality: .high)
        XCTAssertEqual(qualities(t, from: 3), ["\(mid["tr_a"]!):medium"])

        // A hidden track the application marked important still goes first.
        await engine.setPriority(trackSid: "tr_b", priority: 1)
        let third = try await answer(t, 2)
        XCTAssertEqual(third.strings("subscriptions", "trackSid"), ["tr_b", "tr_a", "tr_c"])
    }

    func testAQualitySetWhileTheOfferIsOutIsSentAfterTheAnswer() async throws {
        let t = try await connect(options: EngineOptions(autoSubscribe: false), participants: three)
        let engine = self.engine!
        let sub = Outcome { try await engine.subscribe(trackSid: "tr_a") }
        let pending = try await offer(t, 0)
        await engine.setAdaptive(["tr_a": AdaptiveState(visible: true, quality: .low)])
        XCTAssertEqual(t.sent("subscriptionQuality").count, 0, "the mid is not bound yet")
        try await answer(t, 0)
        _ = try await sub.value()
        await waitUntil("subscriptionQuality after the answer") { t.sent("subscriptionQuality").count == 1 }
        XCTAssertEqual(qualities(t), ["\(pending.strings("subscriptions", "mid")[0]):low"])
    }
}
