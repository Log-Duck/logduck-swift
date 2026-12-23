import XCTest

@testable import LogDuck

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Answers `status` after `delay`, or never answers when `delay` is nil.
/// Records the timeout each request was given.
final class SlowTransport: LogDuckTransport, @unchecked Sendable {
    private let delay: TimeInterval?
    private let status: Int
    /// Waits without looking at cancellation, as a careless transport would.
    private let ignoresCancellation: Bool
    private let lock = NSLock()
    private var timeouts: [TimeInterval] = []

    init(delay: TimeInterval?, status: Int = 200, ignoresCancellation: Bool = false) {
        self.delay = delay
        self.status = status
        self.ignoresCancellation = ignoresCancellation
    }

    var requestTimeouts: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return timeouts
    }

    private func record(_ request: URLRequest) {
        lock.lock()
        defer { lock.unlock() }
        timeouts.append(request.timeoutInterval)
    }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        record(request)
        let wait = delay ?? 3600
        if ignoresCancellation {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + wait) { done.resume() }
            }
        } else {
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(#"{"success":true,"eventId":"e","time":"t"}"#.utf8), response)
    }
}

/// A send never blocks longer than `timeout + maxRetryDelay`, as in the .NET
/// client, whatever the transport does.
final class TimeBudgetTests: XCTestCase {
    private func client(_ transport: LogDuckTransport, timeout: TimeInterval, maxRetryDelay: TimeInterval) -> LogDuckClient {
        LogDuckClient(
            options: LogDuckOptions(
                apiKey: "ld_test_key",
                source: "tests",
                throwOnError: true,
                maxRetryDelay: maxRetryDelay,
                timeout: timeout
            ),
            transport: transport,
            logger: SilentLogger()
        )
    }

    private func timedSend(_ client: LogDuckClient) async -> (elapsed: TimeInterval, error: LogDuckError?) {
        let start = Date()
        do {
            _ = try await client.send(LogDuckEvent(type: "a.b"))
            return (Date().timeIntervalSince(start), nil)
        } catch {
            return (Date().timeIntervalSince(start), error as? LogDuckError)
        }
    }

    /// The review's repro took 5.1 s here: two full attempts and the wait.
    func testAHungServerIsGivenUpOnAtTheBudget() async {
        let transport = SlowTransport(delay: nil)
        let (elapsed, error) = await timedSend(client(transport, timeout: 0.5, maxRetryDelay: 0))

        XCTAssertLessThan(elapsed, 1.0)
        XCTAssertEqual(transport.requestTimeouts.count, 1, "a retry after 1 s cannot fit a 0.5 s budget")
        XCTAssertNil(error?.status)
        XCTAssertTrue(error?.message.contains("timed out") == true, error?.message ?? "no error")
    }

    func testTheTimeoutHoldsForATransportThatIgnoresCancellation() async {
        let transport = SlowTransport(delay: 3, ignoresCancellation: true)
        let (elapsed, error) = await timedSend(client(transport, timeout: 0.5, maxRetryDelay: 0))

        XCTAssertLessThan(elapsed, 1.5)
        XCTAssertNotNil(error)
    }

    /// Budget 1.7 s: the first attempt times out at 0.5, the retry starts at
    /// 1.5 and gets only the 0.2 s that is left.
    func testTheRetryGetsOnlyWhatIsLeftOfTheBudget() async {
        let transport = SlowTransport(delay: nil)
        let (elapsed, error) = await timedSend(client(transport, timeout: 0.5, maxRetryDelay: 1.2))

        XCTAssertNotNil(error)
        XCTAssertLessThan(elapsed, 2.1)
        XCTAssertEqual(transport.requestTimeouts.count, 2)
        XCTAssertEqual(transport.requestTimeouts.first ?? 0, 0.5, accuracy: 0.001)
        XCTAssertLessThan(transport.requestTimeouts.last ?? 1, 0.35)
    }

    func testAnAnswerInsideTheTimeoutIsReturned() async throws {
        let transport = SlowTransport(delay: 0.1)
        let response = try await client(transport, timeout: 2, maxRetryDelay: 0).send(LogDuckEvent(type: "a.b"))
        XCTAssertEqual(response?.eventId, "e")
    }
}
