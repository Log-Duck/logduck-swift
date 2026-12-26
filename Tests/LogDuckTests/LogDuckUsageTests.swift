import XCTest

@testable import LogDuck

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A clock the test moves by hand, for the session timeout.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_790_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

/// Keeps every warning, for the tests that assert on them.
final class RecordingLogger: LogDuckLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func warn(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(message)
    }
}

extension FakeTransport.Reply {
    static func noContent() -> Self {
        Self(status: 204, body: "", headers: [:], error: nil)
    }
}

final class LogDuckUsageTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var directory: URL!
    private var queueFile: URL { directory.appendingPathComponent("usage.json") }
    private let clock = TestClock()

    override func setUp() {
        super.setUp()
        suiteName = "logduck.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("logduck-tests-\(UUID().uuidString)")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        #if os(macOS)
            // Removing the domain leaves an empty file behind.
            let preferences = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            _ = defaults.synchronize()
            try? FileManager.default.removeItem(at: preferences)
        #endif
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// The timer is set far out so only the test decides when a flush runs.
    private func makeUsage(
        _ transport: FakeTransport,
        dimensions: [String: String] = [:],
        userId: String? = nil,
        logger: LogDuckLogger = SilentLogger()
    ) -> LogDuckUsage {
        let clock = self.clock
        return LogDuckUsage(
            key: "ld_client_key",
            userId: userId,
            dimensions: dimensions,
            baseURL: URL(string: "https://api.logduck.com")!,
            transport: transport,
            logger: logger,
            defaults: defaults,
            queueFile: queueFile,
            flushInterval: 600,
            automaticLifecycle: false,
            now: { clock.now }
        )
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func hits(_ request: URLRequest) throws -> [[String: Any]] {
        try XCTUnwrap(body(request)["hits"] as? [[String: Any]])
    }

    private func allHits(_ transport: FakeTransport) throws -> [[String: Any]] {
        try transport.requests.flatMap { try hits($0) }
    }

    private func isHex32(_ value: Any?) -> Bool {
        guard let string = value as? String, string.count == 32 else { return false }
        return string.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private func waitForRequests(_ transport: FakeTransport, _ count: Int) async {
        for _ in 0..<200 where transport.callCount < count {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - Screen views

    func testPostsAScreenViewWithTheContractFields() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport, dimensions: ["section": "shop"])

        usage.screen("Home")
        await usage.flushAndWait()

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.logduck.com/v1/usage")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "text/plain")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-API-Key"))
        XCTAssertEqual(try body(request)["key"] as? String, "ld_client_key")

        let hit = try XCTUnwrap(try hits(request).first)
        XCTAssertTrue(isHex32(hit["id"]))
        XCTAssertEqual(hit["type"] as? String, "screen.view")
        XCTAssertEqual(hit["screen"] as? String, "Home")
        XCTAssertEqual(hit["time"] as? String, "2026-09-21T14:13:20.000Z")
        XCTAssertEqual(hit["platform"] as? String, HitPlatform.current)
        XCTAssertEqual(hit["host"] as? String, Bundle.main.bundleIdentifier ?? "app")
        XCTAssertTrue(isHex32(hit["sessionid"]))
        XCTAssertEqual(hit["sdkversion"] as? String, logDuckSDKVersion)
        XCTAssertEqual(hit["samplerate"] as? Int, 1)
        XCTAssertEqual(hit["dimensions"] as? [String: String], ["section": "shop"])
        XCTAssertNotNil((hit["osversion"] as? String)?.range(of: #"^\w+ \d+\.\d+"#, options: .regularExpression))
        for absent in ["previousscreen", "installid", "userid", "loggedin", "path"] {
            XCTAssertNil(hit[absent], absent)
        }
    }

    func testChainsThePreviousScreen() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.screen("Home")
        usage.screen("Cart")
        usage.screen("Receipt", previous: "Checkout")
        await usage.flushAndWait()

        let sent = try allHits(transport)
        XCTAssertEqual(sent.map { $0["screen"] as? String }, ["Home", "Cart", "Receipt"])
        XCTAssertEqual(sent.map { $0["previousscreen"] as? String }, [nil, "Home", "Checkout"])
        XCTAssertEqual(Set(sent.compactMap { $0["sessionid"] as? String }).count, 1)
    }

    // MARK: - Lifecycle

    func testSendsInstallOnceThenOpen() async throws {
        let transport = FakeTransport([.noContent()])
        let first = makeUsage(transport)
        first.open()
        first.open()
        await first.flushAndWait()
        XCTAssertEqual(try allHits(transport).map { $0["type"] as? String }, ["app.install", "app.open"])
        XCTAssertTrue(defaults.bool(forKey: LogDuckUsage.installedKey))

        let relaunchTransport = FakeTransport([.noContent()])
        let relaunched = makeUsage(relaunchTransport)
        relaunched.open()
        await relaunched.flushAndWait()
        XCTAssertEqual(try allHits(relaunchTransport).map { $0["type"] as? String }, ["app.open"])
    }

    func testANewSessionBeginsAfterThirtyMinutesInTheBackground() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.screen("Home")
        usage.background()
        clock.advance(10 * 60)
        usage.foreground()
        usage.background()
        clock.advance(30 * 60)
        usage.foreground()
        await usage.flushAndWait()

        let sent = try allHits(transport)
        XCTAssertEqual(
            sent.map { $0["type"] as? String },
            ["screen.view", "app.background", "app.foreground", "app.background", "app.foreground"]
        )
        let sessions = sent.map { $0["sessionid"] as? String }
        XCTAssertEqual(Set(sessions[0...3]).count, 1)
        XCTAssertNotEqual(sessions[4], sessions[0])
    }

    func testBackgroundSendsAtOnceInASingleRequest() async throws {
        let transport = FakeTransport([.failure()])
        let usage = makeUsage(transport)

        usage.screen("Home")
        usage.background()
        await waitForRequests(transport, 1)
        await usage.flushAndWait(maxBatches: 0, attempts: 1)

        // No retry: a background flush makes one network call.
        XCTAssertEqual(transport.callCount, 1)
        XCTAssertEqual(try hits(transport.requests[0]).count, 2)
    }

    // MARK: - Identity

    func testConsentMintsAndPersistsAnInstallIdAndWithdrawalRemovesIt() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.screen("Before")
        XCTAssertNil(defaults.string(forKey: LogDuckUsage.installIdKey))

        usage.consent(true)
        let stored = try XCTUnwrap(defaults.string(forKey: LogDuckUsage.installIdKey))
        XCTAssertTrue(isHex32(stored))
        usage.screen("Consented")

        // A later launch reuses it.
        let relaunched = makeUsage(transport)
        relaunched.screen("Relaunched")
        // Sent before withdrawal; a hit still queued would be stripped.
        await usage.flushAndWait()

        usage.consent(false)
        XCTAssertNil(defaults.string(forKey: LogDuckUsage.installIdKey))
        usage.screen("Withdrawn")

        await usage.flushAndWait()
        await relaunched.flushAndWait()

        let byScreen = Dictionary(
            try allHits(transport).map { ($0["screen"] as? String ?? "", $0) },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertNil(byScreen["Before"]?["installid"])
        XCTAssertEqual(byScreen["Consented"]?["installid"] as? String, stored)
        XCTAssertEqual(byScreen["Relaunched"]?["installid"] as? String, stored)
        XCTAssertNil(byScreen["Withdrawn"]?["installid"])
    }

    func testIdentifyAttachesUserIdAndLoggedIn() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.identify("user_42")
        usage.screen("Account")
        usage.identify("")
        usage.screen("SignedOut")
        await usage.flushAndWait()

        let sent = try allHits(transport)
        XCTAssertEqual(sent[0]["userid"] as? String, "user_42")
        XCTAssertEqual(sent[0]["loggedin"] as? Bool, true)
        XCTAssertNil(sent[1]["userid"])
        XCTAssertNil(sent[1]["loggedin"])
        // identify alone stores nothing on the device.
        XCTAssertNil(defaults.string(forKey: LogDuckUsage.installIdKey))
    }

    func testUserIdFromTheInitializerIsOnEveryHitUntilClearIdentity() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport, userId: "  user_42  ")

        usage.consent(true)
        usage.open()
        usage.clearIdentity()
        usage.screen("SignedOut")
        await usage.flushAndWait()

        let sent = try allHits(transport)
        XCTAssertEqual(sent.map { $0["type"] as? String }, ["app.install", "app.open", "screen.view"])
        XCTAssertEqual(sent.map { $0["userid"] as? String }, ["user_42", "user_42", nil])
        XCTAssertEqual(sent.map { $0["loggedin"] as? Bool }, [true, true, nil])
        // The install ID is consent's, not the user's.
        XCTAssertNotNil(sent[2]["installid"])
    }

    func testDropsInvalidDimensions() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.setDimensions(["variant": String(repeating: "x", count: 300), "Bad-Key": "x"])
        usage.screen("Home")
        await usage.flushAndWait()

        let dimensions = try XCTUnwrap(try allHits(transport)[0]["dimensions"] as? [String: String])
        XCTAssertEqual(Array(dimensions.keys), ["variant"])
        XCTAssertEqual(dimensions["variant"]?.count, 256)
    }

    func testDropsAReservedDimensionKeyWithOneWarningAndStillSendsTheHit() async throws {
        let transport = FakeTransport([.noContent()])
        let logger = RecordingLogger()
        let usage = makeUsage(transport, logger: logger)

        usage.setDimensions(["section": "shop", "user_id": "42"])
        usage.screen("Home")
        await usage.flushAndWait()

        let hit = try XCTUnwrap(try allHits(transport).first)
        XCTAssertEqual(hit["screen"] as? String, "Home")
        XCTAssertEqual(hit["dimensions"] as? [String: String], ["section": "shop"])
        XCTAssertEqual(logger.messages.filter { $0.contains("user_id") }.count, 1)
    }

    func testLimitsCountUTF16CodeUnits() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        // 63 emoji (two code units each) and "ab": 128 units, then one more.
        let screen = String(repeating: "\u{1F986}", count: 63) + "abc"
        XCTAssertEqual(screen.utf16.count, 129)
        XCTAssertEqual(screen.count, 66)  // well under 128 characters
        usage.screen(screen)
        // An emoji straddling the limit is dropped whole, never split.
        usage.screen(String(repeating: "\u{1F986}", count: 65))
        await usage.flushAndWait()

        let sent = try allHits(transport)
        let first = try XCTUnwrap(sent[0]["screen"] as? String)
        XCTAssertEqual(first, String(repeating: "\u{1F986}", count: 63) + "ab")
        XCTAssertEqual(first.utf16.count, 128)
        let second = try XCTUnwrap(sent[1]["screen"] as? String)
        XCTAssertEqual(second, String(repeating: "\u{1F986}", count: 64))
        XCTAssertEqual(sent[1]["previousscreen"] as? String, first)
    }

    func testWithdrawingConsentStripsTheInstallIdFromQueuedHits() async throws {
        let failing = FakeTransport([.failure(), .failure()])
        let usage = makeUsage(failing)

        usage.consent(true)
        usage.screen("Queued")
        await usage.flushAndWait()  // fails, so the hit is kept on disk
        let onDisk = try String(contentsOf: queueFile, encoding: .utf8)
        XCTAssertTrue(onDisk.contains("installid"))

        usage.consent(false)
        await usage.flushAndWait(maxBatches: 0, attempts: 1)
        XCTAssertFalse(try String(contentsOf: queueFile, encoding: .utf8).contains("installid"))

        // A later launch reads the stripped queue from disk.
        let relaunchTransport = FakeTransport([.noContent()])
        let relaunched = makeUsage(relaunchTransport)
        await relaunched.flushAndWait()
        let resent = try XCTUnwrap(try allHits(relaunchTransport).first)
        XCTAssertEqual(resent["screen"] as? String, "Queued")
        XCTAssertNil(resent["installid"])
    }

    func testWithdrawingConsentStripsTheInstallIdFromHitsInMemory() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.consent(true)
        usage.screen("Queued")
        usage.consent(false)
        await usage.flushAndWait()

        let hit = try XCTUnwrap(try allHits(transport).first)
        XCTAssertEqual(hit["screen"] as? String, "Queued")
        XCTAssertNil(hit["installid"])
    }

    // MARK: - Batching and the offline queue

    func testFlushesOnItsOwnAtFiftyHits() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        for index in 0..<49 { usage.screen("S\(index)") }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.callCount, 0)

        usage.screen("S49")
        await waitForRequests(transport, 1)

        XCTAssertEqual(transport.callCount, 1)
        XCTAssertEqual(try hits(transport.requests[0]).count, 50)
    }

    func testSendsAtMostFiftyHitsPerRequest() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.background()  // no automatic flush from here on, so the queue builds up
        await waitForRequests(transport, 1)
        for index in 0..<120 { usage.screen("S\(index)") }
        await usage.flushAndWait()

        XCTAssertEqual(try transport.requests.map { try hits($0).count }, [1, 50, 50, 20])
    }

    func testAFailedFlushKeepsTheHitsAndTheNextFlushResendsThem() async throws {
        let transport = FakeTransport([.failure(), .status(503), .noContent()])
        let usage = makeUsage(transport)

        usage.screen("Home")
        usage.screen("Cart")
        await usage.flushAndWait()  // a network failure, then a 503 on the retry
        XCTAssertEqual(transport.callCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: queueFile.path))

        // A later launch picks them up from disk.
        let relaunchTransport = FakeTransport([.noContent()])
        let relaunched = makeUsage(relaunchTransport)
        await relaunched.flushAndWait()
        XCTAssertEqual(try allHits(relaunchTransport).map { $0["screen"] as? String }, ["Home", "Cart"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))

        await usage.flushAndWait()
        let first = try hits(transport.requests[0]).map { $0["id"] as? String }
        let resent = try hits(transport.requests[2]).map { $0["id"] as? String }
        XCTAssertEqual(resent, first)
    }

    func testA4xxDropsTheBatch() async throws {
        let transport = FakeTransport([.status(400), .noContent()])
        let usage = makeUsage(transport)

        usage.screen("Rejected")
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 1)  // never retried

        usage.screen("Accepted")
        await usage.flushAndWait()
        XCTAssertEqual(try hits(transport.requests[1]).map { $0["screen"] as? String }, ["Accepted"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))
    }

    func testStopRecordsNothingFurther() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport)

        usage.screen("Home")
        usage.stop()
        usage.screen("Ignored")
        await usage.flushAndWait()

        XCTAssertEqual(try allHits(transport).map { $0["screen"] as? String }, ["Home"])
    }
}

// MARK: - Batch size, 413 and Retry-After

extension LogDuckUsageTests {
    /// Ten dimensions of 256 three-byte characters: about 7.7 KB per hit, so
    /// fifty of them are far past the server's 64 KiB body cap.
    private var heavyDimensions: [String: String] {
        Dictionary(uniqueKeysWithValues: (0..<10).map { ("dim\($0)", String(repeating: "€", count: 256)) })
    }

    func testCapsEachBatchByBytesAsWellAsCount() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport, dimensions: heavyDimensions)

        usage.background()  // queue without flushing
        await waitForRequests(transport, 1)
        for index in 0..<50 { usage.screen("S\(index)") }
        await usage.flushAndWait()

        let sizes = transport.requests.dropFirst().map { $0.httpBody?.count ?? 0 }
        XCTAssertGreaterThan(sizes.count, 1, "fifty heavy hits must not go in one request")
        XCTAssertTrue(sizes.allSatisfy { $0 <= 65_536 }, "\(sizes)")
        // Each request is as full as it can be: the next hit would not have fit.
        XCTAssertTrue(sizes.dropLast().allSatisfy { $0 > 65_536 - 9_000 }, "\(sizes)")
        XCTAssertEqual(try allHits(transport).dropFirst().count, 50)
    }

    func testA413SplitsTheBatchAndSendsTheHalves() async throws {
        let logger = RecordingLogger()
        let transport = FakeTransport([.status(413), .noContent()])
        let usage = makeUsage(transport, logger: logger)

        for index in 0..<4 { usage.screen("S\(index)") }
        await usage.flushAndWait()

        XCTAssertEqual(try transport.requests.map { try hits($0).count }, [4, 2, 2])
        XCTAssertEqual(
            try transport.requests.dropFirst().flatMap { try hits($0) }.map { $0["screen"] as? String },
            ["S0", "S1", "S2", "S3"]
        )
        XCTAssertFalse(logger.messages.contains { $0.contains("not being recorded") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))
    }

    func testAHitThatAloneGetsA413IsDroppedWithItsOwnWarning() async throws {
        let logger = RecordingLogger()
        let transport = FakeTransport([.status(413)])
        let usage = makeUsage(transport, logger: logger)

        usage.screen("Huge")
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 1)

        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 1, "the hit should be gone")
        XCTAssertTrue(logger.messages.contains { $0.contains("too large") }, "\(logger.messages)")
        // The key is fine: saying hits are not being recorded would be wrong.
        XCTAssertFalse(logger.messages.contains { $0.contains("not being recorded") })
    }

    func testA429KeepsTheHitsAndWaitsForRetryAfter() async throws {
        let transport = FakeTransport([.status(429, headers: ["Retry-After": "10"]), .noContent()])
        let usage = makeUsage(transport)

        usage.screen("Home")
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 1)

        // Inside the window: nothing is sent.
        clock.advance(5)
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 1)

        clock.advance(6)
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 2)
        XCTAssertEqual(try hits(transport.requests[1]).map { $0["screen"] as? String }, ["Home"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))
    }
}

// MARK: - Background time

/// Records when it was begun and ended, measured in requests sent so far.
final class RecordingBackgroundTime: BackgroundTime, @unchecked Sendable {
    private let lock = NSLock()
    private let transport: FakeTransport
    private var recorded: [String] = []

    init(_ transport: FakeTransport) { self.transport = transport }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func append(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(event)
    }

    @MainActor func begin(name: String) -> @Sendable () async -> Void {
        append("begin after \(transport.callCount) requests")
        return { self.append("end after \(self.transport.callCount) requests") }
    }
}

extension LogDuckUsageTests {
    func testTheBackgroundFlushRunsInsideBackgroundTime() async throws {
        let transport = FakeTransport([.noContent()])
        let backgroundTime = RecordingBackgroundTime(transport)
        let clock = self.clock
        let usage = LogDuckUsage(
            key: "ld_client_key",
            dimensions: [:],
            baseURL: URL(string: "https://api.logduck.com")!,
            transport: transport,
            logger: SilentLogger(),
            defaults: defaults,
            queueFile: queueFile,
            flushInterval: 600,
            automaticLifecycle: false,
            now: { clock.now },
            backgroundTime: backgroundTime
        )

        usage.screen("Home")
        usage.background()
        for _ in 0..<200 where backgroundTime.events.count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backgroundTime.events, ["begin after 0 requests", "end after 1 requests"])
    }
}

#if canImport(UIKit) && !os(watchOS)
    extension LogDuckUsageTests {
        /// Outside an app (here, the test runner) there is no UIApplication:
        /// beginning and ending must be a quiet no-op, not a crash.
        func testUIKitBackgroundTimeIsSafeWithoutAnApplication() async {
            let end = await UIKitBackgroundTime().begin(name: "test")
            await end()
            await end()
        }
    }
#endif

// MARK: - Background persistence, background launches, redirects

extension LogDuckUsageTests {
    private func makeUsage(transport: LogDuckTransport, backgroundTime: BackgroundTime? = nil) -> LogDuckUsage {
        let clock = self.clock
        return LogDuckUsage(
            key: "ld_client_key",
            dimensions: [:],
            baseURL: URL(string: "https://api.logduck.com")!,
            transport: transport,
            logger: SilentLogger(),
            defaults: defaults,
            queueFile: queueFile,
            flushInterval: 600,
            automaticLifecycle: false,
            now: { clock.now },
            backgroundTime: backgroundTime
        )
    }

    private func typesOnDisk() throws -> [String] {
        let hits = try JSONDecoder().decode([Hit].self, from: Data(contentsOf: queueFile))
        return hits.map(\.type)
    }

    /// The review's repro: with a foreground flush stuck on a slow server, the
    /// queue file still did not exist a second after `background()`.
    func testBackgroundWritesTheQueueToDiskBeforeReturningEvenWithAFlushInFlight() async throws {
        let transport = SlowTransport(delay: 3, status: 503)
        let usage = makeUsage(transport: transport)

        usage.screen("A")
        usage.flush()
        for _ in 0..<200 where transport.requestTimeouts.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        usage.screen("B")
        usage.background()

        XCTAssertEqual(try typesOnDisk(), ["screen.view", "screen.view", "app.background"])
    }

    func testABackgroundLaunchDefersOpenUntilTheAppBecomesActive() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport: transport)

        usage.launchedInBackground()
        usage.screen("Prefetch")
        usage.enteredBackground()
        await usage.flushAndWait()
        let backgroundSession = try allHits(transport).first?["sessionid"] as? String

        clock.advance(LogDuckUsage.sessionTimeout)
        usage.becameActive()
        usage.becameActive()  // also posted after a pulled-down Control Centre
        await usage.flushAndWait()

        let sent = try allHits(transport)
        XCTAssertEqual(
            sent.map { $0["type"] as? String },
            ["screen.view", "app.install", "app.open"],
            "no app.background for a launch that never was in the foreground, and no app.foreground on activation"
        )
        XCTAssertNotEqual(sent[1]["sessionid"] as? String, backgroundSession, "the visit starts its own session")
    }

    /// An app with scenes is `.background` in `didFinishLaunching` on every
    /// launch, and becomes active a moment later.
    func testAnOrdinaryLaunchThatHadToWaitIsOneSession() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport: transport)

        usage.launchedInBackground()
        usage.screen("Home")
        clock.advance(0.2)
        usage.becameActive()
        usage.screen("Next")
        await usage.flushAndWait()

        let sent = try allHits(transport)
        XCTAssertEqual(
            sent.map { $0["type"] as? String }, ["screen.view", "app.install", "app.open", "screen.view"])
        XCTAssertEqual(Set(sent.map { $0["sessionid"] as? String }).count, 1)
        XCTAssertEqual(sent.last?["previousscreen"] as? String, "Home")
    }

    func testForegroundWithoutABackgroundRecordsNothing() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport: transport)
        usage.open()
        usage.foreground()
        await usage.flushAndWait()
        XCTAssertEqual(try allHits(transport).map { $0["type"] as? String }, ["app.install", "app.open"])
    }

    /// `UserDefaults` posts its notification on the writing thread, before the
    /// write returns. With the lock held there, this never finished.
    func testAnObserverOfUserDefaultsMayCallTheTracker() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport: transport)
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { _ in usage.screen("Observed") }
        defer { NotificationCenter.default.removeObserver(observer) }

        let done = expectation(description: "consent returned")
        DispatchQueue.global().async {
            usage.consent(true)
            usage.consent(false)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertNil(defaults.string(forKey: LogDuckUsage.installIdKey))
    }

    func testTheUserIdIsSentButNeverWrittenToDisk() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport: transport)
        usage.identify("user_42")
        usage.screen("Home")
        usage.background()
        XCTAssertFalse(try String(contentsOf: queueFile, encoding: .utf8).contains("user_42"))
        await usage.flushAndWait()
        XCTAssertEqual(try allHits(transport).map { $0["userid"] as? String }, ["user_42", "user_42"])
    }

    func testStopLeavesTheQueueOnDisk() throws {
        let usage = makeUsage(transport: SlowTransport(delay: 3, status: 503))
        usage.screen("Home")
        usage.stop()
        XCTAssertEqual(try typesOnDisk(), ["screen.view"])
    }

    func testARetryGoesWithoutAnInstallIdWithdrawnMeanwhile() async throws {
        let transport = FakeTransport([.status(503), .noContent()])
        let usage = makeUsage(transport: transport)
        usage.consent(true)
        usage.screen("Home")
        usage.flush()
        await waitForRequests(transport, 1)
        usage.consent(false)
        await usage.flushAndWait()

        let sent = try allHits(transport)
        XCTAssertEqual(sent.map { $0["installid"] != nil }, [true, false])
    }

    func testA503WithRetryAfterIsWaitedOut() async throws {
        let transport = FakeTransport([.status(503, headers: ["Retry-After": "10"]), .noContent()])
        let usage = makeUsage(transport: transport)
        usage.screen("Home")
        await usage.flushAndWait()
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 1)
        clock.advance(11)
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 2)
    }

    func testRecordsNothingOverPlainHTTP() async throws {
        let transport = FakeTransport([.noContent()])
        let logger = RecordingLogger()
        let usage = LogDuckUsage(
            key: "ld_client_key", dimensions: [:], baseURL: URL(string: "http://api.logduck.com")!,
            transport: transport, logger: logger, defaults: defaults, queueFile: queueFile,
            flushInterval: 600, automaticLifecycle: false, now: { Date() })
        usage.open()
        usage.screen("Home")
        await usage.flushAndWait()
        XCTAssertEqual(transport.callCount, 0)
        XCTAssertFalse(defaults.bool(forKey: LogDuckUsage.installedKey))
        XCTAssertTrue(logger.messages.contains { $0.contains("https") })
    }

    func testTheQueueFileBelongsToAKey() throws {
        let one = try XCTUnwrap(LogDuckUsage.defaultQueueFile(key: "ld_one"))
        XCTAssertEqual(one, LogDuckUsage.defaultQueueFile(key: " ld_one\n"))
        XCTAssertNotEqual(one, LogDuckUsage.defaultQueueFile(key: "ld_two"))
        XCTAssertFalse(one.path.contains("ld_one"))
    }

    func testAForegroundLaunchStillRecordsBackgroundAndForeground() async throws {
        let transport = FakeTransport([.noContent()])
        let usage = makeUsage(transport: transport)

        usage.open()
        usage.becameActive()
        usage.enteredBackground()
        usage.becameActive()
        await usage.flushAndWait()

        XCTAssertEqual(
            try allHits(transport).map { $0["type"] as? String },
            ["app.install", "app.open", "app.background", "app.foreground"]
        )
    }

    /// `beginBackgroundTask` must be called before the `didEnterBackground`
    /// handler returns, which is on the main thread.
    func testOnTheMainThreadTheBackgroundTaskBeginsBeforeBackgroundReturns() async throws {
        let transport = FakeTransport([.noContent()])
        let backgroundTime = RecordingBackgroundTime(transport)
        let usage = makeUsage(transport: transport, backgroundTime: backgroundTime)
        usage.screen("Home")

        let begunOnReturn = await MainActor.run { () -> [String] in
            usage.background()
            return backgroundTime.events
        }
        XCTAssertEqual(begunOnReturn, ["begin after 0 requests"])

        for _ in 0..<200 where backgroundTime.events.count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backgroundTime.events, ["begin after 0 requests", "end after 1 requests"])
    }

    func testARedirectDropsTheBatchWithoutARetry() async throws {
        let transport = FakeTransport([.status(302), .noContent()])
        let usage = makeUsage(transport: transport)

        usage.screen("Home")
        await usage.flushAndWait()
        await usage.flushAndWait()

        XCTAssertEqual(transport.callCount, 1)
    }
}
