import XCTest

@testable import LogDuck

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Cancelling the caller's task is the caller's decision: it must stop the
/// work and surface as `CancellationError`, not be retried or reported as a
/// network failure.
final class CancellationTests: XCTestCase {

    private func makeClient(_ transport: LogDuckTransport, throwOnError: Bool = false) -> LogDuckClient {
        LogDuckClient(
            options: LogDuckOptions(apiKey: "ld_test_key", source: "tests", throwOnError: throwOnError),
            transport: transport,
            logger: SilentLogger()
        )
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testCancellingDuringTheRetryDelayStopsTheRetry() async throws {
        // A 503 schedules a retry a second later; the cancel lands inside it.
        let transport = FakeTransport([.status(503), .ok()])
        let client = makeClient(transport)

        let send = Task { try await client.send(LogDuckEvent(type: "user.signup")) }
        await waitUntil { transport.callCount == 1 }
        send.cancel()

        do {
            _ = try await send.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }

        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(transport.callCount, 1, "the retry must not run after cancellation")
    }

    func testAnAlreadyCancelledTaskSendsNothing() async throws {
        let transport = FakeTransport([.ok()])
        let client = makeClient(transport)

        let send = Task {
            // Spin until the cancel below has landed.
            while !Task.isCancelled { await Task.yield() }
            return try await client.send(LogDuckEvent(type: "user.signup"))
        }
        send.cancel()

        do {
            _ = try await send.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        }
        XCTAssertEqual(transport.callCount, 0)
    }

    #if !canImport(FoundationNetworking)
        /// The default transport cancels the URLSession task, rather than
        /// leaving it running with nobody waiting for the answer.
        func testURLSessionTransportCancelsTheRequestWithTheTask() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [HangingProtocol.self]
            let transport = URLSessionTransport(session: URLSession(configuration: configuration))
            let client = makeClient(transport, throwOnError: true)
            HangingProtocol.reset()

            let send = Task { try await client.send(LogDuckEvent(type: "user.signup")) }
            await waitUntil { HangingProtocol.started }
            send.cancel()

            do {
                _ = try await send.value
                XCTFail("expected CancellationError")
            } catch is CancellationError {
            }
            await waitUntil { HangingProtocol.stopped }
            XCTAssertTrue(HangingProtocol.stopped, "the URLSession task was not cancelled")
        }
    #endif
}

#if !canImport(FoundationNetworking)
    /// Accepts a request and never answers it.
    final class HangingProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var _started = false
        nonisolated(unsafe) private static var _stopped = false

        static var started: Bool { lock.withLock { _started } }
        static var stopped: Bool { lock.withLock { _stopped } }
        static func reset() { lock.withLock { _started = false; _stopped = false } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { Self.lock.withLock { Self._started = true } }
        override func stopLoading() { Self.lock.withLock { Self._stopped = true } }
    }
#endif
