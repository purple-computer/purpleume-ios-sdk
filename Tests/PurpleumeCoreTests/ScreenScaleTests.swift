import XCTest
@testable import PurpleumeCore

// O3 KU7: the server (internal/sfu/roomclass.go, screenPixels times classSlack 1.5) does not
// forward a screen share larger than the room's class allows for screens, so the SDK sends it
// scaled down. These values must stay the same as the server's.
final class ScreenScaleRuleTests: XCTestCase {
    func testTheRuleIsTheServers() {
        XCTAssertEqual(MediaMath.screenMaxPixels, ["720p": 5_529_600, "1080p": 12_441_600, "2160p": 49_766_400])
    }

    func testATooLargeScreenIsScaledKeepingItsProportions() throws {
        let fit = try XCTUnwrap(MediaMath.screenShareSize(width: 3840, height: 2160, maxResolution: "720p"))
        XCTAssertEqual(fit.width, 3134)
        XCTAssertEqual(fit.height, 1762)
        let side = try XCTUnwrap(MediaMath.screenShareSize(width: 2160, height: 3840, maxResolution: "720p"))
        XCTAssertEqual(side.width, 1762)
        XCTAssertEqual(side.height, 3134)
        let big = try XCTUnwrap(MediaMath.screenShareSize(width: 7680, height: 4320, maxResolution: "1080p"))
        XCTAssertLessThanOrEqual(big.width * big.height, 12_441_600)
        XCTAssertEqual(big.width % 2, 0)
        XCTAssertEqual(big.height % 2, 0)
        // The encoder's factor sends at most that size.
        let scale = try XCTUnwrap(MediaMath.screenScaleDown(width: 3840, height: 2160, maxResolution: "720p"))
        XCTAssertLessThanOrEqual(Int(3840 / scale), 3134)
        XCTAssertLessThanOrEqual(Int(2160 / scale), 1762)
    }

    func testWhatFitsAnUnknownSizeAndAnUnknownClassAreLeftAlone() {
        XCTAssertNil(MediaMath.screenShareSize(width: 2880, height: 1800, maxResolution: "720p"))
        XCTAssertNil(MediaMath.screenShareSize(width: 3840, height: 2160, maxResolution: "1080p"))
        XCTAssertNil(MediaMath.screenShareSize(width: 7680, height: 4320, maxResolution: "2160p"))
        XCTAssertNil(MediaMath.screenShareSize(width: 0, height: 0, maxResolution: "720p"))
        XCTAssertNil(MediaMath.screenShareSize(width: 3840, height: 2160, maxResolution: nil))
        XCTAssertNil(MediaMath.screenShareSize(width: 3840, height: 2160, maxResolution: "4320p"))
        XCTAssertNil(MediaMath.screenShareSize(width: 3840, height: 2160, maxResolution: "audio"))
        // The SDK's own ReplayKit capture (long side at most 1920) fits every class.
        XCTAssertNil(MediaMath.screenScaleDown(width: 1920, height: 1440, maxResolution: "720p"))
    }
}

final class ScreenScaleEngineTests: EngineTestCase {
    func testA4KScreenIsSentScaledDownInA720pRoom() async throws {
        let t = try await connect(maxResolution: "720p")
        let screen = publish(PublishRequest(media: FakeLocalMedia(.video), source: .screen, owned: true, width: 3840, height: 2160))
        try await answer(t, 0)
        _ = try await screen.value()
        let e = try XCTUnwrap(peer.transceivers[0].encodings.first)
        XCTAssertEqual(e.scaleResolutionDownBy, 2160.0 / 1762.0)
        // The default bitrate follows the size that is sent (3134x1762).
        XCTAssertEqual(e.maxBitrateBps, 2_500_000)

    }

    func testAScaledTransceiverIsReusedOnlyForTheSameScale() {
        func slot(_ encodings: [SendEncoding]) -> PubSlot {
            PubSlot(id: 1, source: .screen, kind: .video, media: FakeLocalMedia(.video), owned: true, encodings: encodings, layers: [])
        }
        let scaled = slot([SendEncoding(rid: nil, maxBitrateBps: 2_500_000, scaleResolutionDownBy: 2160.0 / 1762.0)])
        let plain = slot([SendEncoding(rid: nil, maxBitrateBps: 1_500_000, scaleResolutionDownBy: nil)])
        XCTAssertNotEqual(scaled.poolKey, plain.poolKey)
        XCTAssertEqual(plain.poolKey, slot([]).poolKey)
        XCTAssertEqual(plain.poolKey, "video/")
    }

    func testA4KScreenIsSentAsItIsInA1080pRoom() async throws {
        let t = try await connect(maxResolution: "1080p")
        let screen = publish(PublishRequest(media: FakeLocalMedia(.video), source: .screen, owned: true, width: 3840, height: 2160))
        try await answer(t, 0)
        _ = try await screen.value()
        XCTAssertNil(peer.transceivers[0].encodings.first?.scaleResolutionDownBy)
    }

    func testAServerWithoutMaxResolutionIsNotScaled() async throws {
        let t = try await connect()
        let screen = publish(PublishRequest(media: FakeLocalMedia(.video), source: .screen, owned: true, width: 3840, height: 2160))
        try await answer(t, 0)
        _ = try await screen.value()
        XCTAssertNil(peer.transceivers[0].encodings.first?.scaleResolutionDownBy)
    }
}
