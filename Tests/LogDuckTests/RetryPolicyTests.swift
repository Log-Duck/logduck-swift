import XCTest

@testable import LogDuck

/// The retry rules, tested without any networking.
final class RetryPolicyTests: XCTestCase {

    private func decide(
        _ status: Int,
        attempt: Int = 1,
        retryAfter: String? = nil,
        cap: TimeInterval = 10,
        body: String = ""
    ) -> RetryDecision {
        RetryPolicy.decide(
            status: status,
            retryAfterHeader: retryAfter,
            body: body,
            attempt: attempt,
            maxAttempts: 2,
            maxRetryDelay: cap
        )
    }

    func test2xxSucceeds() {
        XCTAssertEqual(decide(200), .succeed)
        XCTAssertEqual(decide(204), .succeed)
    }

    func test5xxRetriesWhileAttemptsRemain() {
        guard case .retry = decide(503, attempt: 1) else {
            return XCTFail("a 503 on the first attempt should retry")
        }
    }

    func test5xxFailsOnceAttemptsRunOut() {
        guard case .fail = decide(503, attempt: 2) else {
            return XCTFail("a 503 on the last attempt should fail")
        }
    }

    func test4xxNeverRetries() {
        // It will fail identically the second time; retrying only doubles the load.
        for status in [400, 401, 403, 404, 422] {
            guard case .fail = decide(status, attempt: 1) else {
                return XCTFail("\(status) should not retry")
            }
        }
    }

    func testA3xxNeverRetries() {
        // The API never redirects: a 3xx is a wrong baseURL or a proxy.
        for status in [301, 302, 304, 307, 308] {
            guard case .fail = decide(status, attempt: 1) else {
                return XCTFail("\(status) should not retry")
            }
        }
    }

    func testARetryThatDoesNotFitTheBudgetIsNotMade() {
        let decision = RetryPolicy.decide(
            status: 503, retryAfterHeader: nil, body: "", attempt: 1, maxAttempts: 2, maxRetryDelay: 10,
            fits: { _ in false }
        )
        guard case let .fail(error, _) = decision else { return XCTFail("expected a failure") }
        XCTAssertEqual(error.message, "Request failed with status 503 after 1 attempt")
    }

    func test429RetriesWhenTheWaitIsWithinTheCap() {
        guard case let .retry(delay, _) = decide(429, retryAfter: "5", cap: 10) else {
            return XCTFail("a 5s wait under a 10s cap should retry")
        }
        XCTAssertEqual(delay, 5)
    }

    func test429GivesUpWhenTheWaitExceedsTheCap() {
        // The server rate-limits in one-minute windows. Blocking a caller for a
        // full window is worse than dropping the event, so the failure carries
        // retryAfter and lets the application queue it instead.
        guard case let .fail(error, _) = decide(429, retryAfter: "45", cap: 10) else {
            return XCTFail("a 45s wait over a 10s cap should fail")
        }
        XCTAssertEqual(error.retryAfter, 45)
    }

    func testMissingRetryAfterAssumesAFullWindow() {
        XCTAssertEqual(RetryPolicy.parseRetryAfter(nil), 60)
        XCTAssertEqual(RetryPolicy.parseRetryAfter(""), 60)
    }

    func testUnparseableRetryAfterAssumesAFullWindow() {
        // Anything else would risk rounding down to zero and hammering a server
        // that just asked us to back off.
        XCTAssertEqual(RetryPolicy.parseRetryAfter("soon"), 60)
    }

    func testRetryAfterAcceptsDeltaSeconds() {
        XCTAssertEqual(RetryPolicy.parseRetryAfter("30"), 30)
    }

    func testRetryAfterAcceptsAnHTTPDate() {
        // The spec allows either form. Treating the date form as unparseable
        // would fall back to a full minute and delay events needlessly.
        let now = Date(timeIntervalSince1970: 1_785_661_200)  // 2026-08-02T09:00:00Z

        let wait = RetryPolicy.parseRetryAfter("Sun, 02 Aug 2026 09:00:45 GMT", now: now)

        XCTAssertEqual(wait, 45, accuracy: 0.001)
    }

    func testARetryAfterInThePastIsClampedToZero() {
        let now = Date(timeIntervalSince1970: 1_785_661_200)

        XCTAssertEqual(RetryPolicy.parseRetryAfter("Sun, 02 Aug 2026 08:59:30 GMT", now: now), 0)
    }

    func testAnAbsurdRetryAfterIsCappedRatherThanTrapping() {
        let decision = RetryPolicy.decide(
            status: 429, retryAfterHeader: "1e300", body: "", attempt: 1, maxAttempts: 2, maxRetryDelay: 10)
        XCTAssertEqual(failure(decision)?.retryAfter, RetryPolicy.retryAfterMax)
    }

    // MARK: - The server's error body

    private func failure(_ decision: RetryDecision) -> LogDuckError? {
        if case let .fail(error, _) = decision { return error }
        return nil
    }

    private static let capBody =
        #"{"error":{"code":"EVENT_CAP_EXCEEDED","message":"Project event cap reached","details":{"limit":1000,"resetsAt":"2027-01-01T00:00:00.000Z"}},"statusCode":429}"#

    func testTheMonthlyCapNeverRetriesEvenWhenRetryAfterIsShort() throws {
        let error = try XCTUnwrap(failure(decide(429, attempt: 1, retryAfter: "0", body: Self.capBody)))
        XCTAssertEqual(error.code, "EVENT_CAP_EXCEEDED")
        XCTAssertEqual(error.status, 429)
        XCTAssertEqual(error.retryAfter, 0)
        XCTAssertEqual(error.message, "Monthly event cap reached for this project; resets at 2027-01-01T00:00:00.000Z")
    }

    func testTheMonthlyCapSurfacesRetryAfterFromTheHeader() throws {
        let error = try XCTUnwrap(failure(decide(429, retryAfter: "86400", body: Self.capBody)))
        XCTAssertEqual(error.retryAfter, 86_400)
    }

    /// Not the 60-second rate-limit fallback: a guess would have the caller
    /// retry into the same refusal.
    func testTheMonthlyCapWithoutRetryAfterLeavesItNil() throws {
        let body = #"{"error":{"code":"EVENT_CAP_EXCEEDED","message":"cap"}}"#
        let error = try XCTUnwrap(failure(decide(429, body: body)))
        XCTAssertNil(error.retryAfter)
        XCTAssertEqual(error.message, "Monthly event cap reached for this project")
    }

    func testARateLimitCarriesTheServerCode() throws {
        let body = #"{"error":{"code":"RATE_LIMIT_ERROR","message":"Rate limit exceeded"}}"#
        let error = try XCTUnwrap(failure(decide(429, retryAfter: "45", body: body)))
        XCTAssertEqual(error.code, "RATE_LIMIT_ERROR")
        XCTAssertEqual(error.retryAfter, 45)
    }

    func testA4xxUsesTheServerMessageWhenThereIsOne() throws {
        let body = #"{"error":{"code":"VALIDATION_ERROR","message":"type: must match ^[a-z][a-z0-9_.]*$"}}"#
        let error = try XCTUnwrap(failure(decide(400, body: body)))
        XCTAssertEqual(error.message, "type: must match ^[a-z][a-z0-9_.]*$")
        XCTAssertEqual(error.code, "VALIDATION_ERROR")
    }

    func testA4xxWithoutAJSONBodyFallsBackToTheDefaultMessage() throws {
        let cases: [(Int, String)] = [
            (400, "Validation error"),
            (401, "API key missing, invalid, expired or revoked"),
            (403, "Refused: the project or environment is archived, or this key does not allow this origin"),
            (413, "Payload too large"),
            (404, "Request failed with status 404"),
        ]
        for (status, message) in cases {
            for body in ["", "<html>Bad gateway</html>", "{}", #"{"error":"nope"}"#] {
                let error = try XCTUnwrap(failure(decide(status, body: body)))
                XCTAssertEqual(error.message, message, "\(status) with body \(body)")
                XCTAssertNil(error.code)
            }
        }
    }

    func testA413CarriesPayloadTooLarge() throws {
        let body = #"{"error":{"code":"PAYLOAD_TOO_LARGE","message":"Body exceeds 65536 bytes"}}"#
        let error = try XCTUnwrap(failure(decide(413, attempt: 1, body: body)))
        XCTAssertEqual(error.code, "PAYLOAD_TOO_LARGE")
        XCTAssertEqual(error.status, 413)
    }
}
