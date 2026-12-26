import XCTest

@testable import LogDuck

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A transport that answers from a script instead of the network, and records
/// what it was asked to send.
final class FakeTransport: LogDuckTransport, @unchecked Sendable {
    struct Reply {
        let status: Int
        let body: String
        let headers: [String: String]
        let error: Error?

        static func ok() -> Reply {
            Reply(
                status: 200,
                body: #"{"success":true,"eventId":"evt_1","time":"2026-08-02T09:00:00.000Z"}"#,
                headers: [:],
                error: nil
            )
        }

        static func status(_ status: Int, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, body: "{}", headers: headers, error: nil)
        }

        static func failure() -> Reply {
            Reply(
                status: 0,
                body: "",
                headers: [:],
                error: URLError(.notConnectedToInternet)
            )
        }
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    /// Synchronous on purpose: taking a lock inside an `async` function is an
    /// error in the Swift 6 language mode, because the lock could be held
    /// across a suspension point.
    private func nextReply(recording request: URLRequest) -> Reply {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        // The last scripted reply repeats, so a test asserting "never retries"
        // does not have to know how many attempts it is guarding against.
        return replies.count > 1 ? replies.removeFirst() : replies[0]
    }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply = nextReply(recording: request)

        if let error = reply.error { throw error }

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: reply.status,
            httpVersion: "HTTP/1.1",
            headerFields: reply.headers
        )!
        return (Data(reply.body.utf8), response)
    }
}

/// Discards warnings so the test log stays readable.
struct SilentLogger: LogDuckLogger {
    func warn(_ message: String) {}
}

final class LogDuckClientTests: XCTestCase {

    private func makeClient(
        _ transport: FakeTransport,
        throwOnError: Bool = false,
        retryEnabled: Bool = true,
        maxRetryDelay: TimeInterval = 0,
        source: String = "test-suite"
    ) -> LogDuckClient {
        LogDuckClient(
            apiKey: "ld_test_key",
            source: source,
            throwOnError: throwOnError,
            retryEnabled: retryEnabled,
            // Zero by default so a rate-limit retry does not actually sleep.
            maxRetryDelay: maxRetryDelay,
            transport: transport,
            logger: SilentLogger()
        )
    }

    private func body(of request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - The request it builds

    func testPostsToV1EventsWithAuthHeaders() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        _ = try await client.send(LogDuckEvent(type: "user.signup"))

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.logduck.com/v1/events")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "ld_test_key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    }

    func testSendsAnIdempotencyKeyTheServerWillAccept() async throws {
        // The server enforces ^[a-zA-Z0-9_-]{16,36}$ and rejects the request
        // outright without it, so this is part of the contract, not a nicety.
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        _ = try await client.send(LogDuckEvent(type: "user.signup"))

        let key = try XCTUnwrap(
            transport.requests.first?.value(forHTTPHeaderField: "Idempotency-Key")
        )
        XCTAssertNotNil(
            key.range(of: "^[a-zA-Z0-9_-]{16,36}$", options: .regularExpression),
            "\(key) would be rejected by the server"
        )
    }

    func testSourceComesFromTheClientNotTheEvent() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport, source: "checkout-api")

        _ = try await client.send(LogDuckEvent(type: "order.placed"))

        let payload = try body(of: XCTUnwrap(transport.requests.first))
        XCTAssertEqual(payload["source"] as? String, "checkout-api")
    }

    func testOmitsAbsentFieldsRatherThanSendingNull() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        _ = try await client.send(LogDuckEvent(type: "user.signup"))

        let payload = try body(of: XCTUnwrap(transport.requests.first))
        XCTAssertNil(payload["subject"])
        XCTAssertNil(payload["emoji"])
        XCTAssertNil(payload["time"])
        XCTAssertNil(payload["message"])
        XCTAssertNil(payload["sessionid"])
    }

    /// The wire names are the contract, and they are not the Swift property
    /// names. A CloudEvents extension attribute name must be lowercase
    /// alphanumeric, so `sessionId` goes out as `sessionid`. The server
    /// discards what it does not recognise rather than erroring, so getting
    /// this wrong loses the field silently - hence asserting the camelCase
    /// spelling is absent, not just that the lowercase one is present.
    func testSendsCloudEventsWireNames() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        _ = try await client.send(
            LogDuckEvent(
                type: "order.placed",
                subject: "order_9127",
                sessionId: "sess_8f21c",
                message: "Order placed on the Pro plan"
            )
        )

        let payload = try body(of: XCTUnwrap(transport.requests.first))
        XCTAssertEqual(payload["sessionid"] as? String, "sess_8f21c")
        XCTAssertEqual(payload["message"] as? String, "Order placed on the Pro plan")
        XCTAssertNil(payload["sessionId"])
        XCTAssertNil(payload["metadata"])
    }

    func testRejectsAnOverlongMessage() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        let result = try await client.send(
            LogDuckEvent(type: "order.placed", message: String(repeating: "x", count: 501))
        )

        XCTAssertNil(result)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testEncodesStructuredData() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        _ = try await client.send(
            LogDuckEvent(
                type: "order.placed",
                data: ["total": 4999, "currency": "NOK", "gift": false]
            )
        )

        let payload = try body(of: XCTUnwrap(transport.requests.first))
        let data = try XCTUnwrap(payload["data"] as? [String: Any])
        XCTAssertEqual(data["total"] as? Int, 4999)
        XCTAssertEqual(data["currency"] as? String, "NOK")
        XCTAssertEqual(data["gift"] as? Bool, false)
    }

    func testSerialisesTimeAsISO8601() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        _ = try await client.send(
            LogDuckEvent(type: "user.signup", time: Date(timeIntervalSince1970: 1_785_661_200))
        )

        let payload = try body(of: XCTUnwrap(transport.requests.first))
        XCTAssertEqual(payload["time"] as? String, "2026-08-02T09:00:00.000Z")
    }

    func testReturnsTheDecodedResponse() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        let response = try await client.send(LogDuckEvent(type: "user.signup"))

        XCTAssertEqual(response?.eventId, "evt_1")
        XCTAssertEqual(response?.success, true)
    }

    // MARK: - Validation

    func testRejectsAnEmptyTypeWithoutTouchingTheNetwork() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        let response = try await client.send(LogDuckEvent(type: "   "))

        XCTAssertNil(response)
        XCTAssertEqual(transport.callCount, 0)
    }

    func testRejectsOverLongFields() async throws {
        let cases: [LogDuckEvent] = [
            LogDuckEvent(type: String(repeating: "a", count: 101)),
            LogDuckEvent(type: "ok", subject: String(repeating: "a", count: 501)),
            LogDuckEvent(type: "ok", sessionId: String(repeating: "a", count: 257)),
            LogDuckEvent(type: "ok", emoji: String(repeating: "a", count: 33)),
        ]

        for event in cases {
            let transport = FakeTransport([.ok()])
            let client = makeClient(transport)

            let response = try await client.send(event)
            XCTAssertNil(response)
            XCTAssertEqual(transport.callCount, 0, "\(event.type) should not reach the network")
        }
    }

    /// The server counts UTF-16 code units. A family emoji is one Character but
    /// eleven code units, so counting Characters would let three through to a 400.
    func testLengthLimitsCountUTF16CodeUnits() async throws {
        let family = "👨‍👩‍👧‍👦"
        XCTAssertEqual(family.count, 1)
        XCTAssertEqual(family.utf16.count, 11)

        let tooLong: [LogDuckEvent] = [
            LogDuckEvent(type: "ok", emoji: family + family + family),
            LogDuckEvent(type: "ok", message: String(repeating: "😀", count: 251)),
            LogDuckEvent(type: "ok", subject: String(repeating: "é\u{301}", count: 251)),
        ]
        for event in tooLong {
            let transport = FakeTransport([.ok()])
            let response = try await makeClient(transport).send(event)
            XCTAssertNil(response)
            XCTAssertEqual(transport.callCount, 0)
        }

        let transport = FakeTransport([.ok()])
        let response = try await makeClient(transport).send(
            LogDuckEvent(type: "ok", message: String(repeating: "😀", count: 250), emoji: family)
        )
        XCTAssertNotNil(response)
        XCTAssertEqual(transport.callCount, 1)
    }

    func testValidateConfigurationCountsSourceInUTF16CodeUnits() {
        let client = LogDuckClient(
            apiKey: "ld_x", source: String(repeating: "😀", count: 101),
            transport: FakeTransport([.ok()]),
            logger: SilentLogger()
        )
        XCTAssertFalse(client.validateConfiguration())
    }

    /// The server refuses `data` over 57,344 bytes of compact UTF-8 JSON.
    func testRefusesDataOverTheServerByteLimitWithoutSending() async throws {
        // {"k":"…"} is 8 bytes of structure around the value.
        let fits: [String: JSONValue] = ["k": .string(String(repeating: "a", count: 57_344 - 8))]
        let tooBig: [String: JSONValue] = ["k": .string(String(repeating: "a", count: 57_344 - 7))]
        // Measured in UTF-8 bytes: 3 per character here, not 1.
        let wide: [String: JSONValue] = ["k": .string(String(repeating: "€", count: 20_000))]
        // A slash must count as one byte, as JSON.stringify writes it, not two.
        let slashes: [String: JSONValue] = ["k": .string(String(repeating: "/", count: 57_344 - 8))]

        for (data, sent) in [(fits, true), (tooBig, false), (wide, false), (slashes, true)] {
            let transport = FakeTransport([.ok()])
            let response = try await makeClient(transport).send(LogDuckEvent(type: "ok", data: data))
            XCTAssertEqual(response != nil, sent)
            XCTAssertEqual(transport.callCount, sent ? 1 : 0)
        }
    }

    func testOversizedDataThrowsAValidationErrorWhenAskedTo() async {
        let data: [String: JSONValue] = ["k": .string(String(repeating: "a", count: 60_000))]
        do {
            _ = try await makeClient(FakeTransport([.ok()]), throwOnError: true)
                .send(LogDuckEvent(type: "ok", data: data))
            XCTFail("expected a LogDuckError")
        } catch let error as LogDuckError {
            XCTAssertEqual(error.status, 400)
        } catch {
            XCTFail("expected a LogDuckError, got \(error)")
        }
    }

    /// JSON has no NaN. With throwOnError off, that must not escape as an
    /// exception.
    func testANonFiniteNumberFailsQuietlyByDefault() async throws {
        let transport = FakeTransport([.ok()])
        let response = try await makeClient(transport).send(
            LogDuckEvent(type: "ok", data: ["ratio": .double(.nan)])
        )
        XCTAssertNil(response)
        XCTAssertEqual(transport.callCount, 0)
    }

    func testADuplicateKeyInADictionaryLiteralKeepsTheLastValue() {
        let value: JSONValue = ["a": 1, "a": 2]
        XCTAssertEqual(value, .object(["a": 2]))
    }

    func testFlagsAnAPIKeyWithoutTheLdPrefix() {
        let client = LogDuckClient(
            apiKey: "oops", source: "s",
            transport: FakeTransport([.ok()]),
            logger: SilentLogger()
        )

        XCTAssertFalse(client.validateConfiguration())
    }

    func testAcceptsAWellFormedConfiguration() {
        XCTAssertTrue(makeClient(FakeTransport([.ok()])).validateConfiguration())
    }

    // MARK: - Failure handling

    func testReturnsNilInsteadOfThrowingByDefault() async throws {
        // A logging SDK must not take down the code it was meant to observe.
        let transport = FakeTransport([.status(401)])
        let client = makeClient(transport)

        let response = try await client.send(LogDuckEvent(type: "user.signup"))
        XCTAssertNil(response)
    }

    func testThrowsWhenThrowOnErrorIsSet() async {
        let transport = FakeTransport([.status(401)])
        let client = makeClient(transport, throwOnError: true)

        do {
            _ = try await client.send(LogDuckEvent(type: "user.signup"))
            XCTFail("expected a LogDuckError")
        } catch let error as LogDuckError {
            XCTAssertEqual(error.status, 401)
        } catch {
            XCTFail("expected a LogDuckError, got \(error)")
        }
    }

    func testDoesNotRetryA4xx() async throws {
        // A validation error will fail identically the second time; retrying it
        // only doubles the load.
        let transport = FakeTransport([.status(400)])
        let client = makeClient(transport)

        _ = try await client.send(LogDuckEvent(type: "user.signup"))

        XCTAssertEqual(transport.callCount, 1)
    }

    func testRetriesA5xxOnceAndSucceeds() async throws {
        let transport = FakeTransport([.status(503), .ok()])
        let client = makeClient(transport)

        let response = try await client.send(LogDuckEvent(type: "user.signup"))

        XCTAssertEqual(response?.success, true)
        XCTAssertEqual(transport.callCount, 2)
    }

    func testRetriesANetworkFailureOnce() async throws {
        let transport = FakeTransport([.failure(), .ok()])
        let client = makeClient(transport)

        let response = try await client.send(LogDuckEvent(type: "user.signup"))

        XCTAssertEqual(response?.success, true)
        XCTAssertEqual(transport.callCount, 2)
    }

    func testReusesTheSameIdempotencyKeyAcrossARetry() async throws {
        // This is what makes retrying safe: the server deduplicates on the key,
        // so a retry after a timeout cannot double-post the event.
        let transport = FakeTransport([.status(503), .ok()])
        let client = makeClient(transport)

        _ = try await client.send(LogDuckEvent(type: "user.signup"))

        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(
            transport.requests[0].value(forHTTPHeaderField: "Idempotency-Key"),
            transport.requests[1].value(forHTTPHeaderField: "Idempotency-Key")
        )
    }

    func testSendsExactlyOnceWhenRetriesAreDisabled() async throws {
        let transport = FakeTransport([.status(503)])
        let client = makeClient(transport, retryEnabled: false)

        let response = try await client.send(LogDuckEvent(type: "user.signup"))
        XCTAssertNil(response)
        XCTAssertEqual(transport.callCount, 1)
    }

    // MARK: - Rate limits

    func testRetriesARateLimitWithinTheCap() async throws {
        let transport = FakeTransport([
            .status(429, headers: ["Retry-After": "0"]), .ok(),
        ])
        let client = makeClient(transport, maxRetryDelay: 10)

        let response = try await client.send(LogDuckEvent(type: "user.signup"))

        XCTAssertEqual(response?.success, true)
        XCTAssertEqual(transport.callCount, 2)
    }

    func testGivesUpImmediatelyWhenRetryAfterExceedsTheCap() async {
        // The server rate-limits in one-minute windows, so Retry-After can be
        // 60s. Blocking a caller that long is worse than dropping the event.
        let transport = FakeTransport([.status(429, headers: ["Retry-After": "45"])])
        let client = makeClient(transport, throwOnError: true, maxRetryDelay: 10)

        do {
            _ = try await client.send(LogDuckEvent(type: "user.signup"))
            XCTFail("expected a LogDuckError")
        } catch let error as LogDuckError {
            XCTAssertEqual(error.status, 429)
            XCTAssertEqual(error.retryAfter, 45)
            XCTAssertEqual(transport.callCount, 1)
        } catch {
            XCTFail("expected a LogDuckError, got \(error)")
        }
    }

    func testTheMonthlyCapIsNeverRetriedOrWaitedFor() async {
        let body = #"{"error":{"code":"EVENT_CAP_EXCEEDED","message":"cap","details":{"resetsAt":"2027-01-01T00:00:00.000Z"}}}"#
        let transport = FakeTransport([
            FakeTransport.Reply(status: 429, body: body, headers: ["Retry-After": "0"], error: nil), .ok(),
        ])
        let client = makeClient(transport, throwOnError: true, maxRetryDelay: 10)

        do {
            _ = try await client.send(LogDuckEvent(type: "user.signup"))
            XCTFail("expected a LogDuckError")
        } catch let error as LogDuckError {
            XCTAssertEqual(error.code, "EVENT_CAP_EXCEEDED")
            XCTAssertEqual(error.retryAfter, 0)
            XCTAssertTrue(error.message.contains("resets at 2027-01-01T00:00:00.000Z"), error.message)
            XCTAssertEqual(transport.callCount, 1)
        } catch {
            XCTFail("expected a LogDuckError, got \(error)")
        }
    }

    /// timeoutIntervalForRequest alone is an idle timeout: a response that
    /// keeps trickling in never trips it.
    func testTheDefaultTransportTimeoutBoundsTheWholeRequest() {
        let configuration = URLSessionTransport(timeout: 7).session.configuration
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 7)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 7)
    }
}

// MARK: - Configuration, body size, redirects

extension LogDuckClientTests {
    private func client(
        _ transport: FakeTransport,
        apiKey: String = "ld_test_key",
        baseURL: URL = URL(string: "https://api.logduck.com")!,
        logger: LogDuckLogger = SilentLogger(),
        throwOnError: Bool = true
    ) -> LogDuckClient {
        LogDuckClient(
            apiKey: apiKey, source: "tests", throwOnError: throwOnError, maxRetryDelay: 0, baseURL: baseURL,
            transport: transport,
            logger: logger
        )
    }

    private func sendError(_ client: LogDuckClient, _ event: LogDuckEvent = LogDuckEvent(type: "a.b")) async -> LogDuckError? {
        do {
            _ = try await client.send(event)
            return nil
        } catch {
            return error as? LogDuckError
        }
    }

    func testTrimsWhitespaceAroundTheAPIKey() async throws {
        let transport = FakeTransport([.ok()])
        _ = try await client(transport, apiKey: "  ld_test_key\n").send(LogDuckEvent(type: "a.b"))
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "X-API-Key"), "ld_test_key")
    }

    func testAnAPIKeyWithAControlCharacterFailsLocallyWithoutNamingIt() async {
        for key in ["ld_secret\r\nX-Evil: 1", "ld_sec\tret", "ld_sec\u{7F}ret", "ld_sec\u{1}ret"] {
            let transport = FakeTransport([.ok()])
            let logger = RecordingLogger()
            let client = self.client(transport, apiKey: key, logger: logger)

            let error = await sendError(client)
            XCTAssertEqual(error?.message, "API key is invalid")
            XCTAssertEqual(error?.status, 400)
            XCTAssertFalse(client.validateConfiguration())
            XCTAssertEqual(transport.callCount, 0, "a configuration error is never sent")
            XCTAssertFalse(logger.messages.contains { $0.contains("sec") }, "the key must never be logged")
        }
    }

    func testAnEmptyAPIKeyFailsLocally() async {
        let transport = FakeTransport([.ok()])
        let error = await sendError(client(transport, apiKey: "   "))
        XCTAssertEqual(error?.message, "API key is not configured")
        XCTAssertEqual(transport.callCount, 0)
    }

    func testAConfigurationErrorIsQuietByDefault() async throws {
        let transport = FakeTransport([.ok()])
        let response = try await client(transport, apiKey: "", throwOnError: false).send(LogDuckEvent(type: "a.b"))
        XCTAssertNil(response)
        XCTAssertEqual(transport.callCount, 0)
    }

    func testBaseURLMustBeHTTPSExceptOnThisMachine() async {
        let refused = ["http://api.example.com", "ftp://api.example.com", "/v1", "mailto:a@b.c"]
        for url in refused {
            let transport = FakeTransport([.ok()])
            let client = self.client(transport, baseURL: URL(string: url)!)
            let error = await sendError(client)
            XCTAssertEqual(error?.status, 400, url)
            XCTAssertTrue(error?.message.contains("baseURL") == true, url)
            XCTAssertFalse(client.validateConfiguration(), url)
            XCTAssertEqual(transport.callCount, 0, url)
        }

        let accepted = ["https://api.example.com", "http://localhost:5001", "http://127.0.0.1", "http://[::1]:8080"]
        for url in accepted {
            let transport = FakeTransport([.ok()])
            let error = await sendError(client(transport, baseURL: URL(string: url)!))
            XCTAssertNil(error, url)
            XCTAssertEqual(transport.callCount, 1, url)
        }
    }

    /// Each field's own limit is in code units; an escaped control character
    /// is six bytes, so the fields together can pass the server's 64 KiB.
    func testRefusesABodyOverTheServerCapWithoutSending() async {
        let transport = FakeTransport([.ok()])
        func controls(_ count: Int) -> String { String(repeating: "\u{1}", count: count) }
        let client = LogDuckClient(
            apiKey: "ld_test_key", source: controls(200), throwOnError: true,
            transport: transport,
            logger: SilentLogger()
        )
        // Every field at its limit; data at 57,338 of its 57,344 bytes.
        let event = LogDuckEvent(
            type: String(repeating: "a", count: 100),
            subject: controls(500),
            sessionId: controls(256),
            message: controls(500),
            data: ["x": .string(String(repeating: "a", count: 57_330))],
            emoji: controls(32)
        )

        let error = await sendError(client, event)
        XCTAssertEqual(error?.code, "PAYLOAD_TOO_LARGE")
        XCTAssertEqual(error?.status, 413)
        XCTAssertEqual(transport.callCount, 0)
    }

    func testDoesNotRetryARedirect() async {
        for status in [301, 302, 304, 307] {
            let transport = FakeTransport([.status(status), .ok()])
            let error = await sendError(client(transport))
            XCTAssertEqual(error?.status, status)
            XCTAssertEqual(transport.callCount, 1, "\(status) must not be retried")
        }
    }

    func testReportsDataItCannotEncodeAsA400() async throws {
        let client = LogDuckClient(
            apiKey: "ld_test_key", source: "tests", throwOnError: true,
            transport: FakeTransport([]), logger: SilentLogger())
        do {
            _ = try await client.send(LogDuckEvent(type: "a.b", data: ["n": .double(.nan)]))
            XCTFail("expected an error")
        } catch let error as LogDuckError {
            XCTAssertEqual(error.status, 400)
        }
    }

    func testRefusesAKeyThatIsNotPrintableASCII() async throws {
        let transport = FakeTransport([])
        let client = LogDuckClient(
            apiKey: "ld_\u{E6}", source: "tests", transport: transport, logger: SilentLogger())
        XCTAssertFalse(client.validateConfiguration())
        let sent = try await client.send(LogDuckEvent(type: "a.b"))
        XCTAssertNil(sent)
        XCTAssertEqual(transport.callCount, 0)
    }

    func testGivesURLSessionALimitItCanCount() {
        let day: TimeInterval = 24 * 60 * 60
        XCTAssertEqual([0.25, 1, 30, 30.5].map(URLSessionTransport.accepted), [1, 1, 30, 31])
        XCTAssertEqual([0, -1, .infinity, .nan, 1e300].map(URLSessionTransport.accepted), [day, day, day, day, day])
    }
}
