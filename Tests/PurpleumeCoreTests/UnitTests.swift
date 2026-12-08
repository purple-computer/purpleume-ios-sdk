import Foundation
import XCTest
@testable import PurpleumeCore

// Pure-logic tests: no engine, no clock. Ported from sdk/js/test/units.test.ts and rtt.test.ts.

final class RedactionTests: XCTestCase {
    func testFiltersByLevel() {
        let capture = LogCapture()
        let log = capture.logger(.warn)
        log.debug("d")
        log.info("i")
        log.warn("w")
        log.error("e")
        XCTAssertEqual(capture.lines, ["[purpleume] w", "[purpleume] e"])

        let silent = LogCapture()
        let quiet = silent.logger(.silent)
        quiet.error("nothing")
        XCTAssertEqual(silent.lines, [])
    }

    func testRedactsSecretsByFieldName() {
        let redacted = Redactor.redact([
            "token": "abc",
            "resumeToken": "rt_x",
            "sdp": "v=0...",
            "credential": "pw",
            "Authorization": "Bearer x",
            "nested": ["password": "p", "keep": "ok"],
            "list": [["secret": "s", "n": 1]],
            "mid": "0",
        ] as [String: Any?])
        guard let d = redacted as? [String: Any] else {
            XCTFail("expected a dictionary")
            return
        }
        XCTAssertEqual(d["token"] as? String, Redactor.placeholder)
        XCTAssertEqual(d["resumeToken"] as? String, Redactor.placeholder)
        XCTAssertEqual(d["sdp"] as? String, Redactor.placeholder)
        XCTAssertEqual(d["credential"] as? String, Redactor.placeholder)
        XCTAssertEqual(d["Authorization"] as? String, Redactor.placeholder)
        XCTAssertEqual(d["mid"] as? String, "0")
        let nested = d["nested"] as? [String: Any]
        XCTAssertEqual(nested?["password"] as? String, Redactor.placeholder)
        XCTAssertEqual(nested?["keep"] as? String, "ok")
        let list = d["list"] as? [Any]
        let first = list?.first as? [String: Any]
        XCTAssertEqual(first?["secret"] as? String, Redactor.placeholder)
        XCTAssertEqual(first?["n"] as? Int, 1)
    }

    func testRedactsTokensAndSDPInsideStrings() {
        let token = Fixture.token()
        let payload = String(token.split(separator: ".")[1])
        let capture = LogCapture()
        let log = capture.logger(.debug)
        log.debug("joining with \(token)")
        log.info("resume rt_0123456789abcdef failed", ["note": "token was \(token)"])
        log.warn("offer", ["value": "v=0\r\no=- 1 2 IN IP4 0.0.0.0\r\na=ice-pwd:secretpassword\r\n"])
        log.error("failed", ["error": PurpleumeError(.unknown, "bad token \(token)")])
        log.error("candidate a=ice-pwd:anothersecret")
        let text = capture.text
        XCTAssertFalse(text.contains(payload))
        XCTAssertFalse(text.contains("rt_0123456789abcdef"))
        XCTAssertFalse(text.contains("secretpassword"))
        XCTAssertFalse(text.contains("anothersecret"))
        XCTAssertFalse(text.contains("IN IP4"))
        XCTAssertTrue(text.contains(Redactor.placeholder))
        XCTAssertEqual(capture.lines.count, 5)
    }

    func testErrorsCreatedFromOtherErrorsAreRedacted() {
        struct Leaky: Error, CustomStringConvertible {
            let description: String
        }
        let token = Fixture.token()
        let e = PurpleumeError(.unknown, "wrapped", cause: Leaky(description: "request with \(token) failed"))
        XCTAssertNotNil(e.underlying)
        XCTAssertFalse(e.underlying?.contains(String(token.split(separator: ".")[1])) ?? true)
    }

    func testKeepsOrdinaryValues() {
        XCTAssertEqual(Redactor.redact(string: "ICE connected"), "ICE connected")
        XCTAssertEqual(Redactor.redact(42) as? Int, 42)
        XCTAssertEqual(Redactor.redact(true) as? Bool, true)
        XCTAssertEqual(Redactor.redact(nil) as? String, "nil")
    }
}

final class TokenTests: XCTestCase {
    func testDecodesRegionAndDerivesURL() throws {
        let claims = try Token.decode(Fixture.token(region: "sjc", room: "standup", exp: 1_794_704_400))
        XCTAssertEqual(claims.region, "sjc")
        XCTAssertEqual(claims.room, "standup")
        XCTAssertEqual(claims.expiresAtMs, 1_794_704_400_000)
        XCTAssertEqual(Token.regionURL("sjc").absoluteString, "wss://sjc.rtc.purpleume.com/rtc?v=1")
        XCTAssertEqual(try Token.resolveURL(claims, rtcUrl: nil).absoluteString, "wss://sjc.rtc.purpleume.com/rtc?v=1")
        XCTAssertEqual(try Token.decode(Fixture.token(region: "ams1")).region, "ams1")
    }

    func testAcceptsTheRegionGlobalAndDerivesItsURL() throws {
        let claims = try Token.decode(Fixture.token(region: "global"))
        XCTAssertEqual(claims.region, "global")
        XCTAssertEqual(Token.regionURL("global").absoluteString, "wss://global.rtc.purpleume.com/rtc?v=1")
        XCTAssertEqual(try Token.resolveURL(claims, rtcUrl: nil).absoluteString, "wss://global.rtc.purpleume.com/rtc?v=1")
        XCTAssertTrue(Token.isRegionId("global"))
        for region in ["glob", "globals", "Global", "global\n", " global"] {
            XCTAssertFalse(Token.isRegionId(region), region)
            XCTAssertThrowsError(try Token.decode(Fixture.token(region: region)), region)
        }
    }

    func testDecodesNonASCIIClaims() throws {
        let claims = try Token.decode(Fixture.token(room: "standup", extra: ["name": "\u{611B}\u{5B50} \u{1F600}"]))
        XCTAssertEqual(claims.region, "sjc")
    }

    func testDecodesTheProtocolExamplePayload() throws {
        // The payload example of protocol section 2, wrapped into an unsigned JWT.
        let payload = try Fixture.file("token_payload")
        let b64 = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let claims = try Token.decode("eyJhbGciOiJIUzI1NiJ9." + b64 + ".sig")
        XCTAssertEqual(claims.region, "global")
        XCTAssertEqual(claims.room, "standup")
        XCTAssertEqual(claims.expiresAtMs, 1_794_704_400_000)
    }

    func testRejectsAnythingThatIsNotATokenWithARegion() {
        let bad = [
            "",
            "not-a-token",
            "a.b",
            "a..c",
            "a.!!!.c",
            "a.bm90LWpzb24.c",
            Fixture.token(region: nil),
            Fixture.token(region: "SJC"),
            Fixture.token(region: "sj"),
            Fixture.token(region: "sjc12"),
            Fixture.token(region: "sjc.evil.example"),
        ]
        for token in bad {
            XCTAssertThrowsError(try Token.decode(token), "token: \(token.prefix(12))") { error in
                XCTAssertEqual((error as? PurpleumeError)?.code, .invalidToken)
            }
        }
    }

    func testInvalidTokenErrorsDoNotQuoteTheToken() {
        let token = "aaaaaaaaaaaa.bbbbbbbbbbbb.cccccccccccc"
        XCTAssertThrowsError(try Token.decode(token)) { error in
            let e = error as? PurpleumeError
            XCTAssertFalse(e?.message.contains("bbbbbbbbbbbb") ?? true)
            XCTAssertFalse(String(describing: error).contains("bbbbbbbbbbbb"))
        }
    }

    func testNormalisesTheRtcUrlOverride() throws {
        XCTAssertEqual(try Token.overrideURL("http://localhost:7880").absoluteString, "ws://localhost:7880/rtc?v=1")
        XCTAssertEqual(try Token.overrideURL("https://rtc.example.com/").absoluteString, "wss://rtc.example.com/rtc?v=1")
        XCTAssertEqual(try Token.overrideURL("wss://rtc.example.com/custom?x=1&v=9#frag").absoluteString, "wss://rtc.example.com/custom?x=1&v=1")
        for bad in ["ftp://x", "not a url", ""] {
            XCTAssertThrowsError(try Token.overrideURL(bad)) { error in
                XCTAssertEqual((error as? PurpleumeError)?.code, .invalidRequest)
            }
        }
    }

    func testKnowsWhenATokenHasExpired() {
        let claims = TokenClaims(region: "sjc", room: nil, expiresAtMs: 1000)
        XCTAssertFalse(Token.isExpired(claims, nowMs: 999))
        XCTAssertTrue(Token.isExpired(claims, nowMs: 1000))
        XCTAssertFalse(Token.isExpired(TokenClaims(region: "sjc", room: nil, expiresAtMs: nil), nowMs: 1e15))
    }
}

final class PolicyTests: XCTestCase {
    func testTheDefaultPolicyGoesOnUntilAMinuteAfterTheResumeWindow() {
        let d = ReconnectPolicy()
        XCTAssertFalse(d.exhausted(attempt: 10, elapsedMs: 500_000, resumeWindowMs: 60_000))
        XCTAssertFalse(d.exhausted(attempt: 11, elapsedMs: 15_000, resumeWindowMs: 60_000))
        XCTAssertFalse(d.exhausted(attempt: 40, elapsedMs: 119_999, resumeWindowMs: 60_000))
        XCTAssertTrue(d.exhausted(attempt: 40, elapsedMs: 120_000, resumeWindowMs: 60_000))
        XCTAssertTrue(ReconnectPolicy(maxAttempts: 3).exhausted(attempt: 4, elapsedMs: 1_000, resumeWindowMs: 60_000))
        XCTAssertFalse(ReconnectPolicy(maxAttempts: 3).exhausted(attempt: 3, elapsedMs: 1_000, resumeWindowMs: 60_000))
        XCTAssertTrue(ReconnectPolicy(maxAttempts: 0).exhausted(attempt: 1, elapsedMs: 0, resumeWindowMs: 60_000))
    }

    func testBackoffIsExponentialWithFullJitterAndACap() {
        XCTAssertEqual(backoffDelay(attempt: 1, initialDelayMs: 300, maxDelayMs: 5000, random: 1), 300)
        XCTAssertEqual(backoffDelay(attempt: 2, initialDelayMs: 300, maxDelayMs: 5000, random: 1), 600)
        XCTAssertEqual(backoffDelay(attempt: 3, initialDelayMs: 300, maxDelayMs: 5000, random: 1), 1200)
        XCTAssertEqual(backoffDelay(attempt: 10, initialDelayMs: 300, maxDelayMs: 5000, random: 1), 5000)
        XCTAssertEqual(backoffDelay(attempt: 3, initialDelayMs: 300, maxDelayMs: 5000, random: 0.5), 600)
        XCTAssertEqual(backoffDelay(attempt: 3, initialDelayMs: 300, maxDelayMs: 5000, random: 0), 0)
        XCTAssertEqual(backoffDelay(attempt: 0, initialDelayMs: 300, maxDelayMs: 5000, random: 1), 300)
        XCTAssertEqual(backoffDelay(attempt: 500, initialDelayMs: 300, maxDelayMs: 5000, random: 1), 5000)
    }

    func testClassifiesCloseCodesPerProtocolSection6() {
        XCTAssertEqual(ClosePolicy.classify(1000), .terminal(.unknown))
        for code in [1001, 1006, 1011, 1012, 1013] {
            XCTAssertEqual(ClosePolicy.classify(code), .resume, "code \(code)")
        }
        XCTAssertEqual(ClosePolicy.classify(4000), .terminal(.kicked))
        XCTAssertEqual(ClosePolicy.classify(4001), .terminal(.roomClosed))
        XCTAssertEqual(ClosePolicy.classify(4002), .fresh)
        XCTAssertEqual(ClosePolicy.classify(4003), .terminal(.replaced))
        XCTAssertEqual(ClosePolicy.classify(4400), .terminal(.protocolError))
        XCTAssertEqual(ClosePolicy.classify(4401), .token)
        XCTAssertEqual(ClosePolicy.classify(4403), .terminal(.forbidden))
        XCTAssertEqual(ClosePolicy.classify(4408), .resume)
        XCTAssertEqual(ClosePolicy.classify(4429), .rateLimited)
        XCTAssertEqual(ClosePolicy.classify(4503), .capacity)
        // Unknown 4xxx codes mean "do not retry"; any other unknown code is a network fault.
        XCTAssertEqual(ClosePolicy.classify(4999), .terminal(.unknown))
        XCTAssertEqual(ClosePolicy.classify(4123), .terminal(.unknown))
        XCTAssertEqual(ClosePolicy.classify(1015), .resume)
        XCTAssertEqual(ClosePolicy.classify(3000), .resume)
        XCTAssertEqual(ClosePolicy.classify(5000), .resume)
    }

    func testFatalWireErrorsImplyTheirCloseCode() {
        // When the close frame after a fatal error is not seen, the error decides the policy.
        XCTAssertEqual(ClosePolicy.closeCode(forWire: "forbidden"), 4403)
        XCTAssertEqual(ClosePolicy.classify(ClosePolicy.closeCode(forWire: "forbidden")), .terminal(.forbidden))
        for code in ["account_suspended", "banned", "limit_exceeded"] {
            XCTAssertEqual(ClosePolicy.closeCode(forWire: code), 4403, code)
        }
        XCTAssertEqual(ClosePolicy.closeCode(forWire: "invalid_request"), 4400)
        for code in ["unauthorized", "token_expired", "region_mismatch"] {
            XCTAssertEqual(ClosePolicy.closeCode(forWire: code), 4401, code)
        }
        XCTAssertEqual(ClosePolicy.closeCode(forWire: "rate_limited"), 4429)
        XCTAssertEqual(ClosePolicy.closeCode(forWire: "region_at_capacity"), 4503)
        XCTAssertEqual(ClosePolicy.closeCode(forWire: "internal"), 1011)
        XCTAssertEqual(ClosePolicy.closeCode(forWire: "something_new"), 1011)
    }

    func testNamesTheReasonWhenARetryableCloseCannotBeRetried() {
        XCTAssertEqual(ClosePolicy.reasonWithoutRetry(.fresh, code: 4002), .serverRestart)
        XCTAssertEqual(ClosePolicy.reasonWithoutRetry(.token, code: 4401), .unauthorized)
        XCTAssertEqual(ClosePolicy.reasonWithoutRetry(.rateLimited, code: 4429), .rateLimited)
        XCTAssertEqual(ClosePolicy.reasonWithoutRetry(.capacity, code: 4503), .regionAtCapacity)
        XCTAssertEqual(ClosePolicy.reasonWithoutRetry(.resume, code: 4408), .idleTimeout)
        XCTAssertEqual(ClosePolicy.reasonWithoutRetry(.resume, code: 1006), .reconnectFailed)
        XCTAssertEqual(ClosePolicy.reasonWithoutRetry(.terminal(.kicked), code: 4000), .kicked)
    }

    func testAppliesTheContractDefaultsAndComputesDelays() {
        let policy = ReconnectPolicy()
        XCTAssertEqual(policy.maxAttempts, 10)
        XCTAssertEqual(policy.initialDelayMs, 300)
        XCTAssertEqual(policy.maxDelayMs, 5000)
        XCTAssertEqual(ReconnectPolicy(initialDelayMs: 8000, maxDelayMs: 1000).maxDelayMs, 8000)

        XCTAssertEqual(ClosePolicy.reconnectDelay(.resume, attempt: 1, policy: policy, retryAfterMs: nil, random: 1), 300)
        XCTAssertEqual(ClosePolicy.reconnectDelay(.fresh, attempt: 5, policy: policy, retryAfterMs: nil, random: 1), ClosePolicy.freshJitterMs)
        XCTAssertEqual(ClosePolicy.reconnectDelay(.capacity, attempt: 1, policy: policy, retryAfterMs: nil, random: 1), 2000)
        XCTAssertEqual(ClosePolicy.reconnectDelay(.capacity, attempt: 9, policy: policy, retryAfterMs: nil, random: 1), 30_000)
        XCTAssertEqual(ClosePolicy.reconnectDelay(.rateLimited, attempt: 1, policy: policy, retryAfterMs: 7000, random: 0), 7000)
        XCTAssertEqual(ClosePolicy.reconnectDelay(.rateLimited, attempt: 1, policy: policy, retryAfterMs: nil, random: 0), 1000)
        XCTAssertEqual(ClosePolicy.reconnectDelay(.rateLimited, attempt: 1, policy: policy, retryAfterMs: 200, random: 1), 1300)
    }

    func testMapsWireErrorsToPublicCodes() {
        XCTAssertEqual(PurpleumeError.publicCode(wire: "token_expired"), .unauthorized)
        XCTAssertEqual(PurpleumeError.publicCode(wire: "region_mismatch"), .unauthorized)
        XCTAssertEqual(PurpleumeError.publicCode(wire: "banned"), .forbidden)
        XCTAssertEqual(PurpleumeError.publicCode(wire: "not_found"), .notConnected)
        XCTAssertEqual(PurpleumeError.publicCode(wire: "negotiation_failed"), .connectionFailed)
        XCTAssertEqual(PurpleumeError.publicCode(wire: "something_new"), .unknown)
        XCTAssertEqual(PurpleumeError.publicCode(wire: nil), .unknown)

        // A code this SDK version does not list is passed through in `serverCode`.
        let future = PurpleumeError.fromWire(code: "something_new", message: "new", retryAfter: nil)
        XCTAssertEqual(future.code, .unknown)
        XCTAssertEqual(future.serverCode, "something_new")
        XCTAssertEqual(PurpleumeError.fromWire(code: "token_expired", message: nil, retryAfter: nil).serverCode, "token_expired")
        XCTAssertEqual(PurpleumeError.fromWire(code: "forbidden", message: nil, retryAfter: nil).serverCode, "forbidden")
        // No code at all: `unknown`, nothing to pass through.
        XCTAssertNil(PurpleumeError.fromWire(code: nil, message: nil, retryAfter: nil).serverCode)
        XCTAssertNil(PurpleumeError.fromWire(code: "", message: nil, retryAfter: nil).serverCode)
        XCTAssertNil(ErrorMessage.undecodable(fatal: true).asError.serverCode)
        XCTAssertEqual(ErrorMessage.undecodable(fatal: true).asError.code, .unknown)
        // Errors the SDK raises itself have none.
        XCTAssertNil(PurpleumeError(.timeout, "x").serverCode)

        let rate = PurpleumeError.fromWire(code: "rate_limited", message: "slow down", retryAfter: 7)
        XCTAssertEqual(rate.code, .rateLimited)
        XCTAssertEqual(rate.retryAfterMs, 7000)
        XCTAssertTrue(rate.retryable)
        XCTAssertFalse(PurpleumeError.fromWire(code: "token_expired", message: nil, retryAfter: nil).retryable)
        // `error.limit` travels with the error; it is absent unless the server named one.
        XCTAssertNil(rate.limit)
        let full = PurpleumeError.fromWire(code: "region_at_capacity", message: nil, retryAfter: nil, limit: "region_capacity")
        XCTAssertEqual(full.code, .regionAtCapacity)
        XCTAssertEqual(full.limit, "region_capacity")
        XCTAssertEqual(PurpleumeError.code(forClose: 4401), .unauthorized)
        XCTAssertEqual(PurpleumeError.code(forClose: 4000), .forbidden)
        XCTAssertEqual(PurpleumeError.code(forClose: 1006), .connectionFailed)
    }

    func testErrorCodesKeepTheWebSDKStrings() {
        XCTAssertEqual(PurpleumeErrorCode.invalidRequest.rawValue, "invalid_request")
        XCTAssertEqual(PurpleumeErrorCode.unsupported.rawValue, "unsupported_browser")
        XCTAssertEqual(PurpleumeErrorCode.devicePermissionDenied.rawValue, "device_permission_denied")
        XCTAssertEqual(PurpleumeErrorCode.internal.rawValue, "internal")
        XCTAssertEqual(DisconnectReason.clientInitiated.rawValue, "client_initiated")
        XCTAssertEqual(DisconnectReason.regionAtCapacity.rawValue, "region_at_capacity")
        XCTAssertEqual(PurpleumeErrorCode.allCases.count, 20)
    }
}

final class NegotiationQueueTests: XCTestCase {
    func testRunsOneCycleAtATimeAndCollapsesRequestsMadeMeanwhile() {
        var q = NegotiationQueue()
        let a = q.requestTicket()
        let first = q.begin(ready: true)
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.iceRestart, false)
        // Three more requests while the first cycle runs: nothing may start.
        let b = q.requestTicket()
        let c = q.requestTicket(iceRestart: true)
        q.request()
        XCTAssertNil(q.begin(ready: true))
        XCTAssertEqual(q.finish(first!)?.tickets, [a!])
        // They collapse into exactly one follow-up cycle, which restarts ICE.
        let second = q.begin(ready: true)
        XCTAssertEqual(second?.iceRestart, true)
        XCTAssertEqual(q.finish(second!)?.tickets, [b!, c!])
        XCTAssertNil(q.begin(ready: true))
        XCTAssertFalse(q.hasWork)
    }

    func testDoesNotStartWhileNotReady() {
        var q = NegotiationQueue()
        q.request()
        XCTAssertNil(q.begin(ready: false))
        XCTAssertTrue(q.hasWork)
        XCTAssertNotNil(q.begin(ready: true))
    }

    func testCarriesRequestsOverAResetAndRejectsThemOnStop() {
        var q = NegotiationQueue()
        let a = q.requestTicket(iceRestart: true)
        let cycle = q.begin(ready: true)!
        let b = q.requestTicket()
        // The connection under the cycle goes away.
        q.reset()
        XCTAssertNil(q.finish(cycle), "the abandoned cycle must not settle anything")
        XCTAssertTrue(q.hasWork)
        // What was asked for is kept, including the ICE restart, in the original order.
        let again = q.begin(ready: true)!
        XCTAssertTrue(again.iceRestart)
        XCTAssertNotEqual(again.epoch, cycle.epoch)
        let c = q.requestTicket()
        XCTAssertEqual(q.stop().tickets, [a!, b!, c!])
        XCTAssertNil(q.finish(again))
        XCTAssertNil(q.requestTicket())
        XCTAssertNil(q.begin(ready: true))
    }

    func testKeepsGoingAfterAFailedCycle() {
        var q = NegotiationQueue()
        let a = q.requestTicket()
        let cycle = q.begin(ready: true)!
        // The owner decides whether the tickets are resolved or rejected; the queue only hands them back.
        XCTAssertEqual(q.finish(cycle)?.tickets, [a!])
        let b = q.requestTicket()
        let next = q.begin(ready: true)
        XCTAssertNotNil(next)
        XCTAssertEqual(q.finish(next!)?.tickets, [b!])
    }
}

final class StatsTests: XCTestCase {
    private func entry(_ id: String, _ type: String, _ values: [String: StatValue]) -> StatEntry {
        StatEntry(id: id, type: type, values: values)
    }

    func testDerivesTheConnectionTypeFromTheSelectedPair() {
        func report(candidateType: String, proto: String) -> [StatEntry] {
            [
                entry("T", "transport", ["selectedCandidatePairId": .string("P")]),
                entry("P", "candidate-pair", ["localCandidateId": .string("L"), "currentRoundTripTime": .number(0.0423)]),
                entry("L", "local-candidate", ["candidateType": .string(candidateType), "protocol": .string(proto)]),
            ]
        }
        let udp = StatsMath.normalize(report(candidateType: "srflx", proto: "udp"), previous: nil, nowMs: 1000).stats
        XCTAssertEqual(udp.connectionType, .udp)
        XCTAssertEqual(udp.rttMs, 42.3)
        XCTAssertEqual(udp.bitrateUp, 0)
        XCTAssertNil(udp.packetLoss)
        XCTAssertEqual(StatsMath.normalize(report(candidateType: "host", proto: "TCP"), previous: nil, nowMs: 1).stats.connectionType, .tcp)
        XCTAssertEqual(StatsMath.normalize(report(candidateType: "relay", proto: "udp"), previous: nil, nowMs: 1).stats.connectionType, .relay)
        XCTAssertNil(StatsMath.normalize([], previous: nil, nowMs: 1).stats.connectionType)
    }

    func testFallsBackToTheNominatedPairWithoutTransportStats() {
        let report = [
            entry("P1", "candidate-pair", ["localCandidateId": .string("L1"), "nominated": .number(0), "state": .string("succeeded")]),
            entry("P2", "candidate-pair", ["localCandidateId": .string("L2"), "nominated": .number(1), "state": .string("succeeded")]),
            entry("L1", "local-candidate", ["candidateType": .string("host"), "protocol": .string("udp")]),
            entry("L2", "local-candidate", ["candidateType": .string("relay"), "protocol": .string("udp")]),
        ]
        XCTAssertEqual(StatsMath.normalize(report, previous: nil, nowMs: 1).stats.connectionType, .relay)
    }

    func testComputesRatesAndTakesTheWorseOfSendAndReceiveLoss() {
        let first = [
            entry("O", "outbound-rtp", ["bytesSent": .number(1000), "packetsSent": .number(100)]),
            entry("I", "inbound-rtp", ["bytesReceived": .number(2000), "packetsReceived": .number(200), "packetsLost": .number(0)]),
            entry("R", "remote-inbound-rtp", ["packetsLost": .number(0), "roundTripTime": .number(0.2)]),
        ]
        let a = StatsMath.normalize(first, previous: nil, nowMs: 10_000)
        XCTAssertEqual(a.stats.rttMs, 200)
        XCTAssertEqual(a.stats.bitrateUp, 0)

        let second = [
            entry("O", "outbound-rtp", ["bytesSent": .number(126_000), "packetsSent": .number(200)]),
            entry("I", "inbound-rtp", ["bytesReceived": .number(252_000), "packetsReceived": .number(290), "packetsLost": .number(10)]),
            entry("R", "remote-inbound-rtp", ["packetsLost": .number(2), "roundTripTime": .number(0.2)]),
        ]
        let b = StatsMath.normalize(second, previous: a.sample, nowMs: 11_000)
        XCTAssertEqual(b.stats.bitrateUp, 1_000_000)
        XCTAssertEqual(b.stats.bitrateDown, 2_000_000)
        // Receive: 10 lost of 100. Send: 2 lost of 100. The worse one is reported.
        XCTAssertEqual(b.stats.packetLoss ?? -1, 0.1, accuracy: 0.0001)
        XCTAssertEqual(b.stats.timestamp, 11_000)
    }

    func testGradesQuality() {
        func stats(_ rtt: Double?, _ loss: Double?) -> RoomStats {
            RoomStats(rttMs: rtt, packetLoss: loss, bitrateUp: 0, bitrateDown: 0, connectionType: nil, timestamp: 0)
        }
        XCTAssertEqual(StatsMath.quality(of: stats(40, 0)), .excellent)
        XCTAssertEqual(StatsMath.quality(of: stats(nil, nil)), .excellent)
        XCTAssertEqual(StatsMath.quality(of: stats(200, 0)), .good)
        XCTAssertEqual(StatsMath.quality(of: stats(40, 0.02)), .good)
        XCTAssertEqual(StatsMath.quality(of: stats(500, 0)), .poor)
        XCTAssertEqual(StatsMath.quality(of: stats(40, 0.2)), .poor)
    }
}

final class MediaMathTests: XCTestCase {
    func testBitrateDefaultsAndCaps() {
        XCTAssertEqual(MediaMath.cameraBitrate(width: 3840, height: 2160), 8_000_000)
        XCTAssertEqual(MediaMath.cameraBitrate(width: 1920, height: 1080), 2_500_000)
        XCTAssertEqual(MediaMath.cameraBitrate(width: 1280, height: 720), 1_500_000)
        XCTAssertEqual(MediaMath.cameraBitrate(width: 640, height: 360), 800_000)
        XCTAssertEqual(MediaMath.cameraBitrate(width: 320, height: 180), 400_000)
        XCTAssertEqual(MediaMath.screenBitrate(width: 1920, height: 1080), 1_500_000)
        XCTAssertEqual(MediaMath.screenBitrate(width: 2560, height: 1440), 2_500_000)
        XCTAssertEqual(MediaMath.screenBitrate(width: 3840, height: 2160), 5_000_000)
        XCTAssertEqual(MediaMath.cap(wanted: 3_000_000, fallback: 1_000_000, limit: 1_500_000), 1_500_000)
        XCTAssertEqual(MediaMath.cap(wanted: nil, fallback: 1_000_000, limit: 1_500_000), 1_000_000)
        XCTAssertEqual(MediaMath.cap(wanted: nil, fallback: nil, limit: 1_500_000), 1_500_000)
        XCTAssertEqual(MediaMath.cap(wanted: 900_000, fallback: nil, limit: 0), 900_000)
        XCTAssertNil(MediaMath.cap(wanted: nil, fallback: nil, limit: 0))
    }

    func testSimulcastPlanUsesTheFixedRidsLowestFirstAndSplitsTheBudgetExactly() throws {
        let plan = try XCTUnwrap(MediaMath.simulcastPlan(width: 1280, height: 720, totalBps: 1_500_000))
        XCTAssertEqual(plan.encodings.map { $0.rid }, ["q", "h", "f"])
        XCTAssertEqual(plan.encodings.map { $0.scaleResolutionDownBy }, [4, 2, 1])
        XCTAssertEqual(plan.layers, [
            TrackLayer(rid: "q", width: 320, height: 180),
            TrackLayer(rid: "h", width: 640, height: 360),
            TrackLayer(rid: "f", width: 1280, height: 720),
        ])
        // 1:3:11 as floor(T/15), floor(3T/15) and the rest (protocol section 4.10).
        XCTAssertEqual(plan.encodings.map { $0.maxBitrateBps }, [100_000, 300_000, 1_100_000])
        // limits.maxCameraBitrate applies to the sum of the layers: the parts add up to exactly T.
        for total in [1_500_000, 1_234_567, 400_001, 99_999, 14] {
            let p = try XCTUnwrap(MediaMath.simulcastPlan(width: 1280, height: 720, totalBps: total))
            XCTAssertEqual(p.encodings.reduce(0) { $0 + ($1.maxBitrateBps ?? 0) }, total, "total \(total)")
            XCTAssertEqual(p.encodings[0].maxBitrateBps, total / 15)
            XCTAssertEqual(p.encodings[1].maxBitrateBps, 3 * total / 15)
        }
    }

    func testSimulcastPlanFollowsTheLayerTable() throws {
        // Portrait capture: the shorter side decides. Two layers have no `q` and split 1:3.
        let two = try XCTUnwrap(MediaMath.simulcastPlan(width: 360, height: 640, totalBps: 800_000))
        XCTAssertEqual(two.encodings.map { $0.rid }, ["h", "f"])
        XCTAssertEqual(two.encodings.map { $0.scaleResolutionDownBy }, [2, 1])
        XCTAssertEqual(two.encodings.map { $0.maxBitrateBps }, [200_000, 600_000])
        XCTAssertEqual(two.layers, [TrackLayer(rid: "h", width: 180, height: 320), TrackLayer(rid: "f", width: 360, height: 640)])
        let odd = try XCTUnwrap(MediaMath.simulcastPlan(width: 640, height: 360, totalBps: 800_001))
        XCTAssertEqual(odd.encodings.map { $0.maxBitrateBps }, [200_000, 600_001])
        // The thresholds: below 270 one layer, 270 to 539 two, 540 and up three.
        XCTAssertNil(MediaMath.simulcastPlan(width: 320, height: 180, totalBps: 400_000))
        XCTAssertNil(MediaMath.simulcastPlan(width: 480, height: 269, totalBps: 800_000))
        XCTAssertEqual(MediaMath.simulcastPlan(width: 480, height: 270, totalBps: 800_000)?.encodings.count, 2)
        XCTAssertEqual(MediaMath.simulcastPlan(width: 960, height: 539, totalBps: 800_000)?.encodings.count, 2)
        XCTAssertEqual(MediaMath.simulcastPlan(width: 960, height: 540, totalBps: 800_000)?.encodings.count, 3)
        // Layer sizes: the capture size divided by the scale, rounded down to even. The
        // examples of protocol section 4.10:
        XCTAssertEqual(MediaMath.simulcastPlan(width: 640, height: 360, totalBps: nil)?.layers, [
            TrackLayer(rid: "h", width: 320, height: 180), TrackLayer(rid: "f", width: 640, height: 360),
        ])
        XCTAssertEqual(MediaMath.simulcastPlan(width: 854, height: 480, totalBps: nil)?.layers, [
            TrackLayer(rid: "h", width: 426, height: 240), TrackLayer(rid: "f", width: 854, height: 480),
        ])
        XCTAssertEqual(MediaMath.simulcastPlan(width: 1366, height: 768, totalBps: nil)?.layers, [
            TrackLayer(rid: "q", width: 340, height: 192),
            TrackLayer(rid: "h", width: 682, height: 384),
            TrackLayer(rid: "f", width: 1366, height: 768),
        ])
    }

    func testSimulcastPlanForAnUnknownCaptureSizeHasThreeLayersWithRidsOnly() throws {
        let plan = try XCTUnwrap(MediaMath.simulcastPlan(width: 0, height: 0, totalBps: nil))
        XCTAssertEqual(plan.encodings.map { $0.rid }, ["q", "h", "f"])
        XCTAssertEqual(plan.encodings.map { $0.maxBitrateBps }, [nil, nil, nil])
        XCTAssertEqual(plan.layers, [
            TrackLayer(rid: "q", width: nil, height: nil),
            TrackLayer(rid: "h", width: nil, height: nil),
            TrackLayer(rid: "f", width: nil, height: nil),
        ])
        // Encoded for the wire, such an entry carries the rid and nothing else.
        let json = String(data: try JSONEncoder().encode(plan.layers[0]), encoding: .utf8)
        XCTAssertEqual(json, "{\"rid\":\"q\"}")
    }
}

/// The moderation rules of protocol section 4.8 that are plain functions of the state.
final class ModerationRuleTests: XCTestCase {
    func testAnAbsentOrEmptyProcessedInMeansAnalysedNowhere() {
        XCTAssertEqual(ModerationStatus(available: true, failMode: .open, processedIn: "ams").processedIn, "ams")
        XCTAssertNil(ModerationStatus(available: true, failMode: .open).processedIn)
        XCTAssertNil(ModerationStatus(available: true, failMode: .open, processedIn: "").processedIn)
        XCTAssertEqual(
            ModerationStatus(available: true, failMode: .open, processedIn: ""),
            ModerationStatus(available: true, failMode: .open, processedIn: nil))
        // An unknown region id is passed on unchanged; an unknown fail mode is `open`.
        XCTAssertEqual(ModerationStatus(available: true, failMode: .open, processedIn: "xyz9").processedIn, "xyz9")
        XCTAssertEqual(ModerationFailMode(wire: "sideways"), .open)
        XCTAssertEqual(ModerationFailMode(wire: nil), .open)
        XCTAssertEqual(ModerationFailMode(wire: "closed"), .closed)
    }

    func testAvailabilityTransitions() {
        // `available: false`: clear becomes unavailable; flagged and off stay.
        XCTAssertEqual(RoomEngine.availabilityTransition(.clear, false), .unavailable)
        XCTAssertNil(RoomEngine.availabilityTransition(.flagged, false))
        XCTAssertNil(RoomEngine.availabilityTransition(.off, false))
        XCTAssertNil(RoomEngine.availabilityTransition(.unavailable, false))
        // `available: true`: unavailable becomes clear, whatever made it unavailable.
        XCTAssertEqual(RoomEngine.availabilityTransition(.unavailable, true), .clear)
        XCTAssertNil(RoomEngine.availabilityTransition(.clear, true))
        XCTAssertNil(RoomEngine.availabilityTransition(.flagged, true))
        XCTAssertNil(RoomEngine.availabilityTransition(.off, true))
    }

    func testThePlaceholderCoversBlockedTracksAndUnavailableTracksUnderFailModeClosed() {
        func cover(_ state: TrackModerationState, _ action: ModerationAction?, track: ModerationFailMode?, room: ModerationFailMode) -> ModerationCover {
            ModerationCover.of(state: state, action: action, trackFailMode: track, roomFailMode: room)
        }
        let nothing = ModerationCover(blurred: false, placeholder: false)
        let placeholder = ModerationCover(blurred: false, placeholder: true)
        // Flagged: the action decides. `block` means no media arrives, whatever the fail mode.
        XCTAssertEqual(cover(.flagged, .notify, track: nil, room: .closed), nothing)
        XCTAssertEqual(cover(.flagged, .blur, track: nil, room: .closed), ModerationCover(blurred: true, placeholder: false))
        XCTAssertEqual(cover(.flagged, .block, track: nil, room: .open), placeholder)
        XCTAssertEqual(cover(.flagged, .block, track: .open, room: .open), placeholder)
        XCTAssertEqual(cover(.flagged, nil, track: nil, room: .closed), nothing)
        // Unavailable: exactly while the fail mode in force for the track is `closed`. The one
        // of the track's own `trackModerationStatus` wins over the room's.
        XCTAssertEqual(cover(.unavailable, nil, track: nil, room: .closed), placeholder)
        XCTAssertEqual(cover(.unavailable, nil, track: nil, room: .open), nothing)
        XCTAssertEqual(cover(.unavailable, nil, track: .closed, room: .open), placeholder)
        XCTAssertEqual(cover(.unavailable, nil, track: .open, room: .closed), nothing)
        // Clear and off never show anything, and a stale action does not blur or block.
        XCTAssertEqual(cover(.clear, nil, track: .closed, room: .closed), nothing)
        XCTAssertEqual(cover(.off, nil, track: nil, room: .closed), nothing)
        XCTAssertEqual(cover(.clear, .block, track: nil, room: .closed), nothing)
        XCTAssertEqual(cover(.unavailable, .blur, track: nil, room: .open), nothing)
    }
}

final class WireTests: XCTestCase {
    // Every JSON example of docs/protocol.md is a fixture; Scripts/check_fixtures.py verifies
    // that the fixtures still equal the document.

    private func parse(_ name: String) throws -> ServerMessage {
        try XCTUnwrap(ServerMessage.parse(try Fixture.file(name)), "fixture \(name)")
    }

    func testDecodesJoined() throws {
        let m = try parse("joined")
        XCTAssertEqual(m.type, "joined")
        XCTAssertEqual(m.replyTo, 1)
        let j = try XCTUnwrap(m.decode(JoinedMessage.self))
        XCTAssertEqual(j.resumed, false)
        XCTAssertEqual(j.participant.sid, "pa_01JCM4TA1B8F3H6J9M2P5S7VWX")
        XCTAssertEqual(j.participant.identity, "user-42")
        XCTAssertEqual(j.participant.grants?.sources, ["camera", "microphone"])
        XCTAssertEqual(j.room.name, "standup")
        XCTAssertEqual(j.region, "global")
        XCTAssertEqual(j.iceServers?.count, 2)
        XCTAssertEqual(j.iceServers?[1].urls.count, 3)
        XCTAssertEqual(j.iceServers?[1].username, "1794787200:pa_01JCM4TA1B8F3H6J9M2P5S7VWX")
        XCTAssertEqual(j.participants.count, 1)
        XCTAssertEqual(j.participants[0].tracks?.first?.typed?.source, .camera)
        XCTAssertEqual(j.limits?.maxCameraBitrate, 2_000_000)
        XCTAssertEqual(j.resumeWindowMs, 60000)
        XCTAssertEqual(j.pingIntervalMs, 10000)
        XCTAssertEqual(j.moderation?.failMode, "open")
        XCTAssertEqual(j.moderation?.processedIn, "sjc")
        XCTAssertNil(j.moderation?.unmoderatedReason)
        XCTAssertEqual(j.limits?.maxResolution, "720p")
        XCTAssertEqual(j.limits?.maxMessageBytes, 1_048_576)
        XCTAssertEqual(RoomLimits(try XCTUnwrap(j.limits)).maxResolution, "720p")
        // No `joined.data` in the example: messages are not offered, so they cannot be sent.
        let perms = RoomEngine.permissions(of: j)
        XCTAssertEqual(perms, ParticipantPermissions(canPublish: true, canSubscribe: true, sources: [.camera, .microphone], canSendMessages: false))
    }

    func testCanSendMessagesNeedsTheOfferAndNoGrantAgainstIt() throws {
        // Like the Go SDK (sdk/go/rtc/session.go): `joined.data` present AND `grants.message != false`.
        func perms(data: String?, message: String?) throws -> Bool {
            let grants = message.map { ",\"message\":\($0)" } ?? ""
            let offer = data.map { ",\"data\":\($0)" } ?? ""
            let json = """
            {"type":"joined","participant":{"sid":"pa_1","identity":"u","grants":{"publish":true\(grants)}},\
            "room":{"name":"r","sid":"rm_1"},"participants":[]\(offer)}
            """
            let j = try JSONDecoder().decode(JoinedMessage.self, from: Data(json.utf8))
            return RoomEngine.permissions(of: j).canSendMessages
        }
        let offer = "{\"ticket\":\"tk\",\"maxPayloadBytes\":4096}"
        XCTAssertFalse(try perms(data: nil, message: nil))
        XCTAssertFalse(try perms(data: nil, message: "true"))
        XCTAssertTrue(try perms(data: offer, message: nil))
        XCTAssertTrue(try perms(data: offer, message: "true"))
        XCTAssertFalse(try perms(data: offer, message: "false"))
    }

    func testReadsTheRoomLimitsIncludingMaxResolution() throws {
        func limits(_ json: String) throws -> RoomLimits {
            RoomLimits(try JSONDecoder().decode(WireLimits.self, from: Data(json.utf8)))
        }
        let audio = try limits("{\"maxCameraBitrate\":0,\"maxScreenBitrate\":0,\"maxMessageBytes\":65536,\"maxResolution\":\"audio\"}")
        XCTAssertEqual(audio.maxResolution, "audio")
        XCTAssertTrue(audio.isAudioOnly)
        XCTAssertEqual(audio.maxMessageBytes, 65536)
        XCTAssertEqual(audio.maxCameraBitrate, 0)
        // Absent means "720p" (protocol section 3.3).
        let plain = try limits("{\"maxPublishTracks\":4}")
        XCTAssertEqual(plain.maxResolution, "720p")
        XCTAssertFalse(plain.isAudioOnly)
        XCTAssertNil(plain.maxMessageBytes)
        XCTAssertEqual(try limits("{\"maxResolution\":\"2160p\"}").maxResolution, "2160p")
        // A value of the wrong type does not cost the `joined`.
        XCTAssertEqual(try limits("{\"maxResolution\":7,\"maxPublishTracks\":4}").maxPublishTracks, 4)
    }

    func testDecodesEveryServerMessageExample() throws {
        let answer = try XCTUnwrap(try parse("answer").decode(AnswerMessage.self))
        XCTAssertEqual(answer.publications?.map { $0.mid }, ["0", "1"])
        XCTAssertNil(answer.rejected)

        let candidate = try XCTUnwrap(try parse("candidate_2").decode(CandidateMessage.self))
        XCTAssertEqual(candidate.candidate.sdpMid, "0")
        XCTAssertEqual(candidate.candidate.sdpMLineIndex, 0)
        XCTAssertNil(candidate.candidate.usernameFragment)

        let negotiate = try XCTUnwrap(try parse("negotiate").decode(NegotiateMessage.self))
        XCTAssertEqual(negotiate.iceRestart, true)
        XCTAssertNil(negotiate.iceServers)

        let pj = try XCTUnwrap(try parse("participantJoined").decode(ParticipantJoinedMessage.self))
        XCTAssertEqual(pj.participant.identity, "user-7")
        XCTAssertEqual(pj.participant.tracks, [])

        let pl = try XCTUnwrap(try parse("participantLeft").decode(ParticipantLeftMessage.self))
        XCTAssertEqual(pl.reason, "left")

        let tp = try XCTUnwrap(try parse("trackPublished").decode(TrackPublishedMessage.self))
        XCTAssertEqual(tp.track.kind, "video")
        XCTAssertNil(tp.track.layers)

        XCTAssertEqual(try parse("trackUnpublished").decode(TrackUnpublishedMessage.self)?.trackSid, "tr_01JCM4TC6E9H2M5P8S1V4X7Z0A")

        let tm = try XCTUnwrap(try parse("trackMuted").decode(TrackMutedMessage.self))
        XCTAssertTrue(tm.muted)
        XCTAssertEqual(tm.by, "publisher")

        let paused = try XCTUnwrap(try parse("subscriptionPaused").decode(SubscriptionPauseMessage.self))
        XCTAssertEqual(paused.mid, "2")
        XCTAssertEqual(paused.reason, "bandwidth")
        XCTAssertEqual(try parse("subscriptionResumed").decode(SubscriptionPauseMessage.self)?.mid, "2")

        let mod = try XCTUnwrap(try parse("moderation").decode(ModerationMessage.self))
        XCTAssertEqual(mod.state, "flagged")
        XCTAssertEqual(mod.action, "blur")
        XCTAssertEqual(mod.incidentId, "inc_01JCM4TE0G3K6P9R2V5X8Z1A4D")
        XCTAssertNil(mod.reason)
        let pause = try XCTUnwrap(try parse("moderation_2").decode(ModerationMessage.self))
        XCTAssertEqual(pause.state, "paused")
        XCTAssertEqual(pause.reason, "quota")
        XCTAssertEqual(pause.resumesAt, "2027-01-07T00:00:00Z")
        XCTAssertNil(pause.category)
        XCTAssertNil(pause.action)
        XCTAssertEqual(ModerationPause.date(pause.resumesAt), ISO8601DateFormatter().date(from: "2027-01-07T00:00:00Z"))
        XCTAssertEqual(ModerationPause.date("2027-01-07T00:00:00.250Z")?.timeIntervalSince1970, ModerationPause.date(pause.resumesAt).map { $0.timeIntervalSince1970 + 0.25 })
        XCTAssertNil(ModerationPause.date("next month"))
        let resume = try XCTUnwrap(try parse("moderation_3").decode(ModerationMessage.self))
        XCTAssertEqual(resume.state, "resumed")
        XCTAssertNil(resume.reason)

        let status = try XCTUnwrap(try parse("moderationStatus").decode(ModerationStatusMessage.self))
        XCTAssertEqual(status.available, false)
        XCTAssertEqual(status.failMode, "closed")
        XCTAssertNil(status.processedIn)
        let failover = try XCTUnwrap(try parse("moderationStatus_2").decode(ModerationStatusMessage.self))
        XCTAssertEqual(failover.available, true)
        XCTAssertEqual(failover.processedIn, "ams")

        let tms = try XCTUnwrap(try parse("trackModerationStatus").decode(TrackModerationStatusMessage.self))
        XCTAssertEqual(tms.trackSid, "tr_01JCM4TC6E9H2M5P8S1V4X7Z0A")
        XCTAssertEqual(tms.moderation, "unavailable")
        XCTAssertEqual(tms.reason, "project_concurrency")
        XCTAssertEqual(tms.failMode, "closed")

        XCTAssertEqual(try parse("kicked").decode(KickedMessage.self)?.reason, "moderation")
        XCTAssertEqual(try parse("serverRestart").decode(ServerRestartMessage.self)?.graceMs, 30000)

        let errorMessage = try parse("error")
        XCTAssertEqual(errorMessage.replyTo, 12)
        let e = try XCTUnwrap(errorMessage.decode(ErrorMessage.self))
        XCTAssertEqual(e.code, "forbidden")
        XCTAssertEqual(e.fatal, false)
        XCTAssertNil(e.reason)
        let refused = "{\"type\":\"error\",\"code\":\"forbidden\",\"reason\":\"moderation_unavailable_in_region\",\"message\":\"m\",\"fatal\":true}"
        let refusedError = try XCTUnwrap(ServerMessage.parse(refused)?.decode(ErrorMessage.self)).asError
        XCTAssertEqual(refusedError.code, .forbidden)
        XCTAssertEqual(refusedError.reason, "moderation_unavailable_in_region")

        XCTAssertEqual(try parse("pong").decode(PongMessage.self)?.ts, 1_794_700_812_345)
    }

    func testDecodesTheOwnTracksOfAResumedJoinedAndTheLimitOfAnError() throws {
        // A fresh `joined` does not carry the member.
        XCTAssertNil(try XCTUnwrap(try parse("joined").decode(JoinedMessage.self)).participant.tracks)

        let j = try XCTUnwrap(try parse("joined_2").decode(JoinedMessage.self))
        XCTAssertEqual(j.resumed, true)
        let tracks = try XCTUnwrap(j.participant.tracks)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks[0].sid, "tr_01JCM4TB4D7G0K3N6Q9R2T5W8Y")
        XCTAssertEqual(tracks[0].muted, true)
        XCTAssertEqual(tracks[0].mutedBy, "server")
        XCTAssertEqual(tracks[0].moderation, "off")
        XCTAssertNil(tracks[0].moderationFailMode)
        XCTAssertEqual(tracks[1].muted, false)
        XCTAssertNil(tracks[1].mutedBy)
        XCTAssertEqual(tracks[1].moderation, "unavailable")
        XCTAssertEqual(tracks[1].moderationReason, "project_concurrency")
        XCTAssertEqual(tracks[1].moderationFailMode, "closed")
        XCTAssertEqual(j.participants.count, 0)
        XCTAssertEqual(j.moderation?.failMode, "closed")

        // A list this SDK version cannot read does not cost the `joined`.
        let odd = "{\"type\":\"joined\",\"resumed\":true,\"participant\":{\"sid\":\"pa_1\",\"identity\":\"u\",\"tracks\":\"soon\"},\"room\":{\"name\":\"r\",\"sid\":\"rm_1\"},\"participants\":[]}"
        let lenient = try XCTUnwrap(ServerMessage.parse(odd)?.decode(JoinedMessage.self))
        XCTAssertEqual(lenient.participant.sid, "pa_1")
        XCTAssertNil(lenient.participant.tracks)
        // An empty list is a statement ("nothing is published"), not an absence.
        let empty = "{\"type\":\"joined\",\"resumed\":true,\"participant\":{\"sid\":\"pa_1\",\"identity\":\"u\",\"tracks\":[]},\"room\":{\"name\":\"r\",\"sid\":\"rm_1\"},\"participants\":[]}"
        XCTAssertEqual(try XCTUnwrap(ServerMessage.parse(empty)?.decode(JoinedMessage.self)).participant.tracks, [])

        let full = try XCTUnwrap(try parse("error_2").decode(ErrorMessage.self))
        XCTAssertEqual(full.code, "limit_exceeded")
        XCTAssertEqual(full.fatal, true)
        XCTAssertEqual(full.limit, "room_participants")
        XCTAssertEqual(full.asError.code, .limitExceeded)
        XCTAssertEqual(full.asError.limit, "room_participants")
        XCTAssertNil(try XCTUnwrap(try parse("error").decode(ErrorMessage.self)).limit)

        let answer = "{\"type\":\"answer\",\"replyTo\":7,\"sdp\":\"v=0\",\"publications\":[],\"rejected\":[{\"mid\":\"1\",\"code\":\"limit_exceeded\",\"limit\":\"publish_tracks\"},{\"mid\":\"2\",\"code\":\"forbidden\"}]}"
        let rejected = try XCTUnwrap(ServerMessage.parse(answer)?.decode(AnswerMessage.self)?.rejected)
        XCTAssertEqual(rejected.map { $0.limit }, ["publish_tracks", nil])
    }

    func testIgnoresUnknownFieldsAndToleratesMissingOptionalOnes() throws {
        let text = "{\"type\":\"trackPublished\",\"relay\":{\"x\":1},\"future\":true,\"participantSid\":\"pa_1\",\"track\":{\"sid\":\"tr_1\",\"kind\":\"video\",\"source\":\"camera\",\"extra\":[1,2],\"layers\":[{\"rid\":\"q\",\"width\":320,\"height\":180},{\"rid\":\"f\"}]}}"
        let tp = try XCTUnwrap(ServerMessage.parse(text)?.decode(TrackPublishedMessage.self))
        XCTAssertNil(tp.track.muted)
        XCTAssertEqual(tp.track.layers, [TrackLayer(rid: "q", width: 320, height: 180), TrackLayer(rid: "f", width: nil, height: nil)])
        // A source this SDK does not know is not typed, and therefore skipped by the engine.
        let odd = "{\"type\":\"trackPublished\",\"participantSid\":\"pa_1\",\"track\":{\"sid\":\"tr_2\",\"kind\":\"video\",\"source\":\"hologram\",\"muted\":false,\"moderation\":\"off\"}}"
        XCTAssertNil(try XCTUnwrap(ServerMessage.parse(odd)?.decode(TrackPublishedMessage.self)).track.typed)
    }

    func testParseRejectsFramesThatAreNotMessages() {
        XCTAssertNil(ServerMessage.parse("not json"))
        XCTAssertNil(ServerMessage.parse("[1,2,3]"))
        XCTAssertNil(ServerMessage.parse("null"))
        XCTAssertNil(ServerMessage.parse("{\"no\":\"type\"}"))
        XCTAssertNil(ServerMessage.parse("{\"type\":7}"))
        XCTAssertEqual(ServerMessage.parse("{\"type\":\"x\",\"replyTo\":\"oops\"}")?.type, "x")
        XCTAssertNil(ServerMessage.parse("{\"type\":\"x\",\"replyTo\":\"oops\"}")?.replyTo)
    }

    func testIceServerAcceptsASingleURLString() throws {
        let data = Data("{\"urls\":\"stun:stun.example.com:3478\"}".utf8)
        XCTAssertEqual(try JSONDecoder().decode(WireIceServer.self, from: data).urls, ["stun:stun.example.com:3478"])
    }

    private func object(_ text: String?) throws -> NSDictionary {
        let data = Data(try XCTUnwrap(text).utf8)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data, options: []) as? NSDictionary)
    }

    private func encoded<M: ClientMessage>(_ message: M, id: Int?) throws -> NSDictionary {
        var m = message
        m.id = id
        return try object(WireEncoding.encode(m))
    }

    func testEncodesClientMessagesExactlyLikeTheProtocolExamples() throws {
        // offer: the example of section 3.2, field for field.
        let offerExample = try object(try Fixture.file("offer"))
        let offer = OfferRequest(
            sdp: try XCTUnwrap(offerExample["sdp"] as? String),
            publications: [
                OfferRequest.Publication(mid: "0", source: .microphone, layers: nil),
                OfferRequest.Publication(mid: "1", source: .camera, layers: nil),
            ],
            subscriptions: [
                OfferRequest.Subscription(mid: "2", trackSid: "tr_01JCM4TC6E9H2M5P8S1V4X7Z0A", quality: .low),
            ])
        XCTAssertEqual(try encoded(offer, id: 7), offerExample)

        let simulcast = OfferRequest.Publication(mid: "1", source: .camera, layers: [
            TrackLayer(rid: "q", width: 320, height: 180),
            TrackLayer(rid: "h", width: 640, height: 360),
            TrackLayer(rid: "f", width: 1280, height: 720),
        ])
        let simulcastJSON = String(data: try JSONEncoder().encode(simulcast), encoding: .utf8)
        XCTAssertEqual(try object(simulcastJSON), try object(try Fixture.file("publication_simulcast")))

        let candidateExample = try object(try Fixture.file("candidate"))
        let init_ = try XCTUnwrap(candidateExample["candidate"] as? NSDictionary)
        let candidate = CandidateRequest(candidate: WireCandidate(
            candidate: try XCTUnwrap(init_["candidate"] as? String), sdpMid: "0", sdpMLineIndex: 0, usernameFragment: "4ZcD"))
        XCTAssertEqual(try encoded(candidate, id: nil), candidateExample)

        XCTAssertEqual(
            try encoded(MuteRequest(trackSid: "tr_01JCM4TB4D7G0K3N6Q9R2T5W8Y", muted: true), id: 12),
            try object(try Fixture.file("mute")))
        XCTAssertEqual(
            try encoded(SubscriptionQualityRequest(mid: "2", quality: .low), id: 31),
            try object(try Fixture.file("subscriptionQuality")))
        XCTAssertEqual(try encoded(LeaveRequest(), id: nil), try object(try Fixture.file("leave")))
        XCTAssertEqual(try encoded(PingRequest(ts: 1_794_700_812_345), id: nil), try object(try Fixture.file("ping")))

        // join: same members as the example; the client block names this SDK.
        let join = try encoded(JoinRequest(token: "t", resume: nil, platform: "ios/17.4"), id: 1)
        let joinExample = try object(try Fixture.file("join"))
        XCTAssertEqual(Set(join.allKeys.compactMap { $0 as? String }), Set(joinExample.allKeys.compactMap { $0 as? String }))
        XCTAssertEqual((join["client"] as? NSDictionary)?["sdk"] as? String, "ios")
        XCTAssertNil(join["resume"])
        let resuming = try encoded(JoinRequest(token: "t", resume: JoinRequest.Resume(participantSid: "pa_1", resumeToken: "rt_1"), platform: nil), id: 1)
        XCTAssertEqual(resuming["resume"] as? NSDictionary, ["participantSid": "pa_1", "resumeToken": "rt_1"])
    }

    func testAudioSubscriptionsCarryNoQuality() throws {
        let offer = OfferRequest(sdp: "x", publications: [], subscriptions: [
            OfferRequest.Subscription(mid: "0", trackSid: "tr_a", quality: nil),
        ])
        let json = try encoded(offer, id: 1)
        let sub = try XCTUnwrap((json["subscriptions"] as? [NSDictionary])?.first)
        XCTAssertNil(sub["quality"])
        XCTAssertEqual(json["publications"] as? [NSDictionary], [])
    }
}

// MARK: - RTT

private final class ScriptedFetcher: HTTPFetcher, @unchecked Sendable {
    enum Step {
        case ok(wallMs: Double, networkMs: Double?, serverTiming: String?)
        case status(Int, headers: [String: String])
        case fail(PurpleumeErrorCode)
        case body(String)
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var _urls: [URL] = []

    init(_ steps: [Step]) {
        self.steps = steps
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _urls
    }

    func get(url: URL, timeoutMs: Int) async throws -> HTTPResult {
        lock.lock()
        _urls.append(url)
        let step: Step = steps.isEmpty ? .fail(.connectionFailed) : steps.removeFirst()
        lock.unlock()
        switch step {
        case .ok(let wallMs, let networkMs, let serverTiming):
            var headers: [String: String] = [:]
            if let st = serverTiming { headers["server-timing"] = st }
            return HTTPResult(status: 204, headers: headers, body: Data(), wallMs: wallMs, networkMs: networkMs)
        case .status(let status, let headers):
            return HTTPResult(status: status, headers: headers, body: Data(), wallMs: 1, networkMs: nil)
        case .fail(let code):
            throw PurpleumeError(code, "scripted failure")
        case .body(let text):
            return HTTPResult(status: 200, headers: [:], body: Data(text.utf8), wallMs: 1, networkMs: nil)
        }
    }
}

final class RttTests: XCTestCase {
    private let regionsBody = "{\"data\":[{\"id\":\"sjc\",\"name\":\"San Jose, US\",\"status\":\"available\",\"pingUrl\":\"https://sjc.rtc.purpleume.com/ping\",\"moderation\":{\"mode\":\"local\"}},{\"id\":\"ams\",\"status\":\"mystery\",\"pingUrl\":\"https://ams.rtc.purpleume.com/ping\",\"moderation\":{\"mode\":\"remote\",\"processedIn\":\"sjc\"}},{\"name\":\"broken\"}]}"

    func testSummarizesMedianMinimumAndInterquartileRange() {
        let s = RttMath.summarize([30, 10, 20, 40, 100])
        XCTAssertEqual(s.rttMs, 30)
        XCTAssertEqual(s.minMs, 10)
        XCTAssertEqual(s.jitterMs, 20)
        let even = RttMath.summarize([10, 20])
        XCTAssertEqual(even.rttMs, 15)
        XCTAssertEqual(even.jitterMs, 5)
        let one = RttMath.summarize([12.345])
        XCTAssertEqual(one.rttMs, 12.35, accuracy: 0.011)
        XCTAssertEqual(one.jitterMs, 0)
        let none = RttMath.summarize([])
        XCTAssertEqual(none.rttMs, 0)
        XCTAssertEqual(none.minMs, 0)
    }

    func testParsesServerTiming() {
        XCTAssertEqual(RttMath.parseServerTiming("app;dur=0.4, db;dur=1"), 1.4, accuracy: 0.0001)
        XCTAssertEqual(RttMath.parseServerTiming("cache;desc=\"hit\";dur=\"2.5\""), 2.5, accuracy: 0.0001)
        XCTAssertEqual(RttMath.parseServerTiming("miss, total;DUR = 3"), 3, accuracy: 0.0001)
        XCTAssertEqual(RttMath.parseServerTiming("no-duration"), 0)
        XCTAssertEqual(RttMath.parseServerTiming(nil), 0)
        XCTAssertEqual(RttMath.parseServerTiming(""), 0)
    }

    func testRoundTripPrefersNetworkTimingAndNeverGoesNegative() {
        func result(wall: Double, net: Double?, st: String?) -> HTTPResult {
            HTTPResult(status: 204, headers: st.map { ["server-timing": $0] } ?? [:], body: Data(), wallMs: wall, networkMs: net)
        }
        XCTAssertEqual(RttMath.roundTrip(of: result(wall: 50, net: 30, st: "app;dur=2")), 28, accuracy: 0.0001)
        XCTAssertEqual(RttMath.roundTrip(of: result(wall: 50, net: nil, st: "app;dur=2")), 48, accuracy: 0.0001)
        XCTAssertEqual(RttMath.roundTrip(of: result(wall: 50, net: 0, st: nil)), 50, accuracy: 0.0001)
        XCTAssertEqual(RttMath.roundTrip(of: result(wall: 1, net: 1, st: "app;dur=9")), 0)
    }

    func testMeasureDiscardsTheWarmUp() async throws {
        let fetcher = ScriptedFetcher([
            .ok(wallMs: 400, networkMs: 300, serverTiming: nil), // warm-up: DNS + TLS
            .ok(wallMs: 30, networkMs: 21, serverTiming: "app;dur=1"),
            .ok(wallMs: 30, networkMs: 31, serverTiming: "app;dur=1"),
            .ok(wallMs: 30, networkMs: 41, serverTiming: "app;dur=1"),
        ])
        let r = try await measureRtt(.pingUrl("https://sjc.rtc.purpleume.com/ping"), options: MeasureRttOptions(samples: 3, fetcher: fetcher))
        XCTAssertEqual(r.samples, [20, 30, 40])
        XCTAssertEqual(r.rttMs, 30)
        XCTAssertEqual(r.minMs, 20)
        XCTAssertNil(r.region)
        XCTAssertEqual(fetcher.urls.count, 4)
        // Every request has its own cache-busting URL.
        XCTAssertEqual(Set(fetcher.urls.map { $0.absoluteString }).count, 4)
        XCTAssertTrue(fetcher.urls.allSatisfy { $0.absoluteString.hasPrefix("https://sjc.rtc.purpleume.com/ping?_=") })
    }

    func testMeasureResolvesARegionIdThroughListRegions() async throws {
        let fetcher = ScriptedFetcher([
            .body(regionsBody),
            .ok(wallMs: 10, networkMs: nil, serverTiming: nil),
            .ok(wallMs: 12, networkMs: nil, serverTiming: nil),
        ])
        let r = try await measureRtt(.region("sjc"), options: MeasureRttOptions(samples: 1, apiUrl: "https://api.example.com/", fetcher: fetcher))
        XCTAssertEqual(r.region, "sjc")
        XCTAssertEqual(r.samples, [12])
        XCTAssertEqual(fetcher.urls.first?.absoluteString, "https://api.example.com/v1/regions")
    }

    func testMeasureRejectsUnknownRegions() async {
        do {
            _ = try await measureRtt(.region("NOPE"), options: MeasureRttOptions(fetcher: ScriptedFetcher([])))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? PurpleumeError)?.code, .regionUnknown)
        }
        do {
            _ = try await measureRtt(.region("hnd"), options: MeasureRttOptions(fetcher: ScriptedFetcher([.body(regionsBody)])))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? PurpleumeError)?.code, .regionUnknown)
        }
    }

    func testMeasureKeepsTheSamplesThatSucceeded() async throws {
        let fetcher = ScriptedFetcher([
            .ok(wallMs: 100, networkMs: nil, serverTiming: nil),
            .ok(wallMs: 10, networkMs: nil, serverTiming: nil),
            .fail(.timeout),
            .ok(wallMs: 20, networkMs: nil, serverTiming: nil),
        ])
        let r = try await measureRtt(.pingUrl("https://x.example/ping"), options: MeasureRttOptions(samples: 3, fetcher: fetcher))
        XCTAssertEqual(r.samples, [10, 20])
    }

    func testMeasureFailsFastWhenNothingSucceeds() async {
        let unreachable = ScriptedFetcher([.fail(.connectionFailed), .fail(.connectionFailed), .fail(.connectionFailed)])
        do {
            _ = try await measureRtt(.pingUrl("https://x.example/ping"), options: MeasureRttOptions(samples: 5, fetcher: unreachable))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? PurpleumeError)?.code, .connectionFailed)
        }
        // Warm-up plus one sample, not all five.
        XCTAssertEqual(unreachable.urls.count, 2)

        let slow = ScriptedFetcher([.fail(.timeout), .fail(.timeout)])
        do {
            _ = try await measureRtt(.pingUrl("https://x.example/ping"), options: MeasureRttOptions(samples: 5, fetcher: slow))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? PurpleumeError)?.code, .timeout)
        }

        let aborted = ScriptedFetcher([.fail(.aborted)])
        do {
            _ = try await measureRtt(.pingUrl("https://x.example/ping"), options: MeasureRttOptions(fetcher: aborted))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? PurpleumeError)?.code, .aborted)
        }
        XCTAssertEqual(aborted.urls.count, 1)
    }

    func testListRegionsReturnsTheContractShape() async throws {
        let regions = try await listRegions(options: ListRegionsOptions(fetcher: ScriptedFetcher([.body(regionsBody)])))
        XCTAssertEqual(regions.count, 2)
        XCTAssertEqual(regions[0].id, "sjc")
        XCTAssertEqual(regions[0].name, "San Jose, US")
        XCTAssertEqual(regions[0].status, .available)
        XCTAssertEqual(regions[0].moderationMode, .local)
        XCTAssertNil(regions[0].moderationProcessedIn)
        // No name: the id stands in. An unknown status is read as unavailable.
        XCTAssertEqual(regions[1].name, "ams")
        XCTAssertEqual(regions[1].status, .unavailable)
        XCTAssertEqual(regions[1].moderationMode, .remote)
        XCTAssertEqual(regions[1].moderationProcessedIn, "sjc")
    }

    func testListRegionsReadsTheLocationOfEachEdge() async throws {
        let body = """
        {"data":[{"id":"global","status":"available","pingUrl":"https://sjc.rtc.purpleume.com/ping","moderation":{"mode":"local"},"edges":[        {"id":"nrt1","pop":"nrt","rtcUrl":"wss://nrt1.rtc.purpleume.com/rtc","pingUrl":"https://nrt1.rtc.purpleume.com/ping"},        {"id":"sin1","pop":"","rtcUrl":"wss://sin1.rtc.purpleume.com/rtc","pingUrl":"https://sin1.rtc.purpleume.com/ping"},        {"id":"lax1","rtcUrl":"wss://lax1.rtc.purpleume.com/rtc","pingUrl":"https://lax1.rtc.purpleume.com/ping"}]}]}
        """
        let regions = try await listRegions(options: ListRegionsOptions(fetcher: ScriptedFetcher([.body(body)])))
        // An empty or missing pop (older servers): the edge is a location of its own.
        XCTAssertEqual(regions.first?.edges.map { $0.pop }, ["nrt", nil, nil])
    }

    func testListRegionsReadsTheCoresOfTheGlobalEntry() async throws {
        let body = """
        {"data":[{"id":"global","name":"Global","status":"available","pingUrl":"https://sjc.rtc.purpleume.com/ping",\
        "rtcUrl":"wss://global.rtc.purpleume.com/rtc","moderation":{"mode":"local"},"cores":[\
        {"id":"sjc","name":"Fremont","status":"available","rtcUrl":"wss://sjc.rtc.purpleume.com/rtc","pingUrl":"https://sjc.rtc.purpleume.com/ping"},\
        {"id":"ams","name":"Amsterdam","status":"degraded","rtcUrl":"wss://ams.rtc.purpleume.com/rtc","pingUrl":"https://ams.rtc.purpleume.com/ping"},\
        {"id":"x1","status":"retired","rtcUrl":"wss://x1.rtc.purpleume.com/rtc","pingUrl":"https://x1.rtc.purpleume.com/ping"},\
        {"id":"bad"}]}]}
        """
        let regions = try await listRegions(options: ListRegionsOptions(fetcher: ScriptedFetcher([.body(body)])))
        XCTAssertEqual(regions.first?.cores, [
            RegionCore(id: "sjc", name: "Fremont", status: .available, rtcUrl: "wss://sjc.rtc.purpleume.com/rtc", pingUrl: "https://sjc.rtc.purpleume.com/ping"),
            RegionCore(id: "ams", name: "Amsterdam", status: .degraded, rtcUrl: "wss://ams.rtc.purpleume.com/rtc", pingUrl: "https://ams.rtc.purpleume.com/ping"),
            RegionCore(id: "x1", name: "x1", status: .unavailable, rtcUrl: "wss://x1.rtc.purpleume.com/rtc", pingUrl: "https://x1.rtc.purpleume.com/ping"),
        ])
        // An older server lists no cores.
        let old = try await listRegions(options: ListRegionsOptions(fetcher: ScriptedFetcher([.body(regionsBody)])))
        XCTAssertEqual(old[0].cores, [])
    }

    func testListRegionsMapsFailures() async {
        func code(_ steps: [ScriptedFetcher.Step]) async -> PurpleumeError? {
            do {
                _ = try await listRegions(options: ListRegionsOptions(fetcher: ScriptedFetcher(steps)))
                return nil
            } catch {
                return error as? PurpleumeError
            }
        }
        let limited = await code([.status(429, headers: ["retry-after": "3"])])
        XCTAssertEqual(limited?.code, .rateLimited)
        XCTAssertEqual(limited?.retryAfterMs, 3000)
        let down = await code([.status(503, headers: [:])])
        XCTAssertEqual(down?.code, .connectionFailed)
        let garbage = await code([.body("<html>")])
        XCTAssertEqual(garbage?.code, .connectionFailed)
        let shape = await code([.body("{\"data\":{}}")])
        XCTAssertEqual(shape?.code, .connectionFailed)
    }
}
