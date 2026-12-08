import Foundation
import XCTest
@testable import PurpleumeCore

// The pieces of logic behind the codec order, the bounded event queue, the publish guard, the token timeout and the shared audio session that PurpleumeRTC uses.

final class VideoCodecPreferenceTests: XCTestCase {
    func testKeepsVP8AndH264WithTheirCompanionsVP8First() {
        // The order libwebrtc lists its video capabilities in.
        let names = ["H264", "H264", "VP8", "VP9", "AV1", "H265", "rtx", "red", "ulpfec", "flexfec-03"]
        let order = VideoCodecPreference.order(names)
        XCTAssertEqual(order.map { names[$0] }, ["VP8", "H264", "H264", "rtx", "red", "ulpfec", "flexfec-03"])
    }

    func testNothingUsableGivesAnEmptyList() {
        XCTAssertEqual(VideoCodecPreference.order(["VP9", "AV1"]), [])
    }
}

final class DeadlineTests: XCTestCase {
    func testTimesOutAnOperationThatIgnoresCancellation() async {
        let clock = ManualScheduler()
        let hold = Hold()
        defer { hold.release() }
        let task = Task {
            try await withDeadline(ms: 10_000, tag: .tokenProvider, scheduler: clock, message: "late") {
                await hold.wait()
                return "never"
            }
        }
        let fired = await clock.fireWhenPending(.tokenProvider)
        XCTAssertEqual(fired, 10_000)
        do {
            _ = try await task.value
            XCTFail("expected a timeout")
        } catch let e as PurpleumeError {
            XCTAssertEqual(e.code, .timeout)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testReturnsTheResultAndStopsTheTimer() async throws {
        let clock = ManualScheduler()
        let value = try await withDeadline(ms: 10_000, tag: .tokenProvider, scheduler: clock, message: "late") { "ok" }
        XCTAssertEqual(value, "ok")
        await waitUntil("timer cancelled") { clock.pending(.tokenProvider).isEmpty }
    }

    func testPassesTheOperationsErrorThrough() async {
        let clock = ManualScheduler()
        do {
            _ = try await withDeadline(ms: 10_000, tag: .tokenProvider, scheduler: clock, message: "late") { () -> String in
                throw PurpleumeError(.unauthorized, "no")
            }
            XCTFail("expected an error")
        } catch let e as PurpleumeError {
            XCTAssertEqual(e.code, .unauthorized)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}

final class PublishClaimsTests: XCTestCase {
    func testASecondClaimOfTheSameSourceIsRefusedUntilReleased() throws {
        var claims = PublishClaims()
        try claims.claim(.camera, kind: .video)
        XCTAssertThrowsError(try claims.claim(.camera, kind: .video)) { error in
            XCTAssertEqual((error as? PurpleumeError)?.code, .invalidRequest)
        }
        // Other sources are independent.
        try claims.claim(.screen, kind: .video)
        claims.release(.camera)
        XCTAssertFalse(claims.isClaimed(.camera))
        try claims.claim(.camera, kind: .video)
    }
}

final class AudioSessionUsersTests: XCTestCase {
    func testOnlyTheFirstActivatesAndOnlyTheLastDeactivates() {
        let users = AudioSessionUsers()
        XCTAssertTrue(users.acquire(), "first room")
        XCTAssertFalse(users.acquire(), "second room")
        // Closed in the order they were opened: the first room leaving keeps the session.
        XCTAssertFalse(users.release())
        XCTAssertTrue(users.release())
        // An extra release (a room that never activated) does not go below zero.
        XCTAssertFalse(users.release())
        XCTAssertEqual(users.users, 0)
        XCTAssertTrue(users.acquire())
    }
}

final class EventDropWarningTests: XCTestCase {
    func testKeepsTheNewest256AndWarnsOnce() async {
        let capture = LogCapture()
        let warning = EventDropWarning(logger: capture.logger(.warn))
        var captured: AsyncStream<Int>.Continuation!
        let stream = AsyncStream<Int>(bufferingPolicy: .bufferingNewest(EventDropWarning.buffered)) { captured = $0 }
        for i in 0..<300 { warning.yield(i, to: captured) }
        captured.finish()
        var received: [Int] = []
        for await i in stream { received.append(i) }
        XCTAssertEqual(received, Array(44..<300))
        XCTAssertEqual(capture.lines.filter { $0.contains("dropped") }.count, 1)
    }

    func testNoWarningWhileTheConsumerKeepsUp() {
        let capture = LogCapture()
        let warning = EventDropWarning(logger: capture.logger(.warn))
        var captured: AsyncStream<Int>.Continuation!
        _ = AsyncStream<Int>(bufferingPolicy: .bufferingNewest(EventDropWarning.buffered)) { captured = $0 }
        for i in 0..<256 { warning.yield(i, to: captured) }
        XCTAssertEqual(capture.lines, [])
    }
}

/// An operation that ignores cancellation and returns only when released.
final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if released {
                lock.unlock()
                c.resume()
                return
            }
            waiting.append(c)
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        released = true
        let all = waiting
        waiting = []
        lock.unlock()
        for c in all { c.resume() }
    }
}
