import XCTest

@testable import LogDuck

/// The event type check, the user id and its default, and where the end user is.
final class UserFieldsTests: XCTestCase {
    private func makeClient(_ transport: FakeTransport, userId: String? = nil) -> LogDuckClient {
        LogDuckClient(
            options: LogDuckOptions(
                apiKey: "ld_test_key", source: "test-suite", throwOnError: true, userId: userId),
            transport: transport,
            logger: SilentLogger()
        )
    }

    private func body(_ transport: FakeTransport, _ index: Int = 0) throws -> [String: String] {
        let data = try XCTUnwrap(transport.requests[index].httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    private func sent(_ event: LogDuckEvent, userId: String? = nil) async throws -> [String: String] {
        let transport = FakeTransport([.ok()])
        try await makeClient(transport, userId: userId).send(event)
        return try body(transport)
    }

    private func refusal(
        _ event: LogDuckEvent, userId: String? = nil, file: StaticString = #filePath, line: UInt = #line
    ) async -> String {
        let transport = FakeTransport([.ok()])
        do {
            try await makeClient(transport, userId: userId).send(event)
            XCTFail("the event was sent", file: file, line: line)
            return ""
        } catch let error as LogDuckError {
            XCTAssertEqual(error.status, 400, file: file, line: line)
            XCTAssertNil(error.code, file: file, line: line)
            XCTAssertEqual(transport.callCount, 0, file: file, line: line)
            return error.message
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
            return ""
        }
    }

    private func event(_ configure: (inout LogDuckEvent) -> Void) -> LogDuckEvent {
        var event = LogDuckEvent(type: "order.placed")
        configure(&event)
        return event
    }

    func testRefusesATypeTheServerWouldRefuse() async {
        for type in [
            "order-placed", "order placed", "2fa.enabled", ".order", "_order", "ordre.fullført",
            "order.placed\n", " order.placed",
        ] {
            let message = await refusal(LogDuckEvent(type: type))
            XCTAssertTrue(message.contains("must start with a letter"), "\(type): \(message)")
        }
    }

    func testSendsAValidTypeAsWritten() async throws {
        for type in ["order.placed", "Order.Placed", "a", "user_signup.v2"] {
            let body = try await sent(LogDuckEvent(type: type))
            XCTAssertEqual(body["type"], type)
        }
    }

    func testTheEventsUserIdWinsOverTheDefault() async throws {
        let cases: [(own: String?, fallback: String?, expected: String?)] = [
            (nil, "default", "default"), ("event", "default", "event"), ("event", nil, "event"),
            ("", "default", nil), (nil, "", nil),
        ]
        for (own, fallback, expected) in cases {
            let body = try await sent(event { $0.userId = own }, userId: fallback)
            XCTAssertEqual(body["userid"], expected)
        }
    }

    func testAChangedDefaultAppliesToTheNextSend() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)
        client.userId = "user_42"
        try await client.send(LogDuckEvent(type: "order.placed"))
        client.userId = nil
        try await client.send(LogDuckEvent(type: "order.placed"))
        XCTAssertEqual(try body(transport, 0)["userid"], "user_42")
        XCTAssertNil(try body(transport, 1)["userid"])
    }

    func testAUserIdIsAtMost128Characters() async throws {
        let tooLong = String(repeating: "x", count: 129)
        let own = await refusal(event { $0.userId = tooLong })
        XCTAssertEqual(own, "userId exceeds 128 characters")
        let fallback = await refusal(event { _ in }, userId: tooLong)
        XCTAssertEqual(fallback, "default userId exceeds 128 characters")
        // The event's own id is what would be sent, so the default does not matter.
        _ = try await sent(event { $0.userId = String(repeating: "x", count: 128) }, userId: tooLong)

        XCTAssertFalse(makeClient(FakeTransport([.ok()]), userId: tooLong).validateConfiguration())
        XCTAssertTrue(makeClient(FakeTransport([.ok()]), userId: "user_42").validateConfiguration())
    }

    func testSendsEveryFieldUnderItsWireName() async throws {
        let body = try await sent(
            LogDuckEvent(
                type: "order.placed", userId: "user_42", userIp: "203.0.113.7", userCountry: "NO",
                userRegion: "Vestland", userCity: "Bergen", userLatitude: 60.39205, userLongitude: -5.3221))
        XCTAssertEqual(
            body,
            [
                "type": "order.placed", "source": "test-suite", "userid": "user_42", "userip": "203.0.113.7",
                "usercountry": "NO", "userregion": "Vestland", "usercity": "Bergen", "userlat": "60.39",
                "userlon": "-5.32",
            ])
    }

    func testSendsNothingThatIsNotSet() async throws {
        let body = try await sent(event { _ in })
        XCTAssertEqual(body, ["type": "order.placed", "source": "test-suite"])
    }

    func testRefusesACountryThatIsNotTwoLetters() async {
        for country in ["NOR", "N", "", "N0", "ÅL", "Å", "NO\n"] {
            let message = await refusal(event { $0.userCountry = country })
            XCTAssertTrue(message.hasPrefix("userCountry must be"), "\(country): \(message)")
        }
    }

    func testRefusesABlankIpOrPlaceName() async {
        for blank in ["", "  ", "\u{200B}\u{2060}"] {
            let ip = await refusal(event { $0.userIp = blank })
            XCTAssertTrue(ip.hasPrefix("userIp must not be blank"), ip)
            let region = await refusal(event { $0.userCountry = "NO"; $0.userRegion = blank })
            XCTAssertTrue(region.hasPrefix("userRegion must not be blank"), region)
            let city = await refusal(event { $0.userCountry = "NO"; $0.userCity = blank })
            XCTAssertTrue(city.hasPrefix("userCity must not be blank"), city)
        }
    }

    func testMeasuresAPlaceNameAfterTrimmingIt() async throws {
        let hundred = String(repeating: "x", count: 100)
        _ = try await sent(event { $0.userCountry = "NO"; $0.userCity = " \(hundred) " })
        let message = await refusal(event { $0.userCountry = "NO"; $0.userCity = hundred + "x" })
        XCTAssertEqual(message, "userCity exceeds 100 characters")
    }

    func testARegionOrCityNeedsACountry() async {
        let city = await refusal(event { $0.userCity = "Bergen" })
        XCTAssertEqual(city, "userCountry is required with userCity")
        let region = await refusal(event { $0.userRegion = "Vestland" })
        XCTAssertEqual(region, "userCountry is required with userRegion")
    }

    func testRefusesAPositionTheServerWouldRefuse() async {
        let cases: [(latitude: Double?, longitude: Double?, message: String)] = [
            (60.39, nil, "must be set together"), (nil, 5.32, "must be set together"),
            (90.001, 5.32, "userLatitude must be"), (.nan, 5.32, "userLatitude must be"),
            (60.39, -180.001, "userLongitude must be"), (60.39, .infinity, "userLongitude must be"),
        ]
        for (latitude, longitude, expected) in cases {
            let message = await refusal(event { $0.userLatitude = latitude; $0.userLongitude = longitude })
            XCTAssertTrue(message.contains(expected), message)
        }
    }

    func testAcceptsThePolesAndTheDateLine() async throws {
        let body = try await sent(event { $0.userLatitude = -90; $0.userLongitude = 180 })
        XCTAssertEqual(body["userlat"], "-90.00")
        XCTAssertEqual(body["userlon"], "180.00")
    }
}
