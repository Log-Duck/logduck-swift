import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The version reported in the `User-Agent` header. Kept in step with the git
/// tag by the release workflow, which fails if the two disagree.
let logDuckSDKVersion = "2.1.0"

/// How the client performs a request. Injectable so tests need no network.
public protocol LogDuckTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Sends events to LogDuck.
///
/// ```swift
/// let logduck = LogDuckClient(options: .init(apiKey: "ld_...", source: "ios-app"))
/// try? await logduck.send(LogDuckEvent(type: "user.signup", subject: "user_42"))
/// ```
///
/// One instance is enough for a process — it holds no per-request state.
public final class LogDuckClient: Sendable {
    private let options: LogDuckOptions
    private let transport: LogDuckTransport
    private let logger: LogDuckLogger

    public init(
        options: LogDuckOptions,
        transport: LogDuckTransport? = nil,
        logger: LogDuckLogger = PrintLogger()
    ) {
        self.options = options
        self.transport = transport ?? URLSessionTransport(timeout: options.timeout)
        self.logger = logger

        if options.apiKey.isEmpty {
            logger.warn("API key is not configured - all requests will fail")
        }
        if options.source.isEmpty {
            logger.warn("source is not configured - all requests will fail")
        }
    }

    // MARK: - Configuration

    /// Checks the configuration without sending anything.
    ///
    /// Returns `false` and logs a warning for each problem, which makes it
    /// useful as a startup assertion.
    @discardableResult
    public func validateConfiguration() -> Bool {
        var valid = true

        if options.apiKey.isEmpty {
            logger.warn("validation failed: API key is not configured")
            valid = false
        } else if !options.apiKey.hasPrefix("ld_") {
            logger.warn("validation failed: API key must start with 'ld_'")
            valid = false
        }

        if options.source.isEmpty {
            logger.warn("validation failed: source is not configured")
            valid = false
        } else if options.source.utf16.count > Limits.source {
            logger.warn("validation failed: source exceeds \(Limits.source) characters")
            valid = false
        }

        return valid
    }

    // MARK: - Sending

    /// Sends one event.
    ///
    /// Returns the created event, or `nil` when the send failed and
    /// ``LogDuckOptions/throwOnError`` is off (the default). Throws a
    /// ``LogDuckError`` only when that option is on.
    ///
    /// Cancelling the calling task is the exception: it stops the request in
    /// flight or the wait before a retry, and `send` throws `CancellationError`
    /// whatever `throwOnError` says — cancellation is the caller's own
    /// decision, not a failure to hide from it.
    @discardableResult
    public func send(_ event: LogDuckEvent) async throws -> LogDuckResponse? {
        if let problem = validate(event) {
            return try fail(LogDuckError(problem, status: 400), "validation failed: \(problem)")
        }

        let request: URLRequest
        let dataBytes: Int
        do {
            dataBytes = try event.data.map { try compactJSON($0).count } ?? 0
            // One key for the whole call, reused across retries: that is what
            // makes a retry safe, since the server deduplicates on it.
            request = try buildRequest(for: event, idempotencyKey: Self.idempotencyKey())
        } catch {
            // A non-finite Double is the usual cause: JSON has no NaN.
            return try fail(
                LogDuckError("Failed to encode event: \(error)"),
                "event failed: could not encode payload"
            )
        }

        if dataBytes > Limits.dataBytes {
            let problem = "data is \(dataBytes) bytes as JSON; the limit is \(Limits.dataBytes)"
            return try fail(LogDuckError(problem, status: 400), "validation failed: \(problem)")
        }

        let outcome = try await performWithRetry(
            request,
            transport: transport,
            maxAttempts: options.retryEnabled ? 2 : 1,
            maxRetryDelay: options.maxRetryDelay,
            logger: logger
        )

        switch outcome {
        case let .succeeded(payload):
            return try decode(payload)
        case let .failed(error, warning):
            return try fail(error, warning)
        }
    }

    // MARK: - Request construction

    /// In UTF-16 code units, which is what the server's `.max()` counts (a
    /// JavaScript string's length) and what the .NET client's `.Length` counts.
    /// `String.count` counts grapheme clusters instead, so a family emoji is 1
    /// here and 11 on the server.
    private enum Limits {
        static let type = 100
        static let source = 200
        static let subject = 500
        static let sessionId = 256
        static let message = 500
        static let emoji = 10
        /// Bytes, not code units: the server measures `data` as compact UTF-8
        /// JSON. 56 KiB of the 64 KiB body cap, leaving room for the rest.
        static let dataBytes = 56 * 1024
    }

    private func validate(_ event: LogDuckEvent) -> String? {
        if event.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "type is required"
        }
        if event.type.utf16.count > Limits.type { return "type exceeds \(Limits.type) characters" }
        if options.source.isEmpty { return "source is not configured" }
        if options.source.utf16.count > Limits.source {
            return "source exceeds \(Limits.source) characters"
        }
        if let subject = event.subject, subject.utf16.count > Limits.subject {
            return "subject exceeds \(Limits.subject) characters"
        }
        if let sessionId = event.sessionId, sessionId.utf16.count > Limits.sessionId {
            return "sessionId exceeds \(Limits.sessionId) characters"
        }
        if let message = event.message, message.utf16.count > Limits.message {
            return "message exceeds \(Limits.message) characters"
        }
        if let emoji = event.emoji, emoji.utf16.count > Limits.emoji {
            return "emoji exceeds \(Limits.emoji) characters"
        }
        return nil
    }

    private func buildRequest(for event: LogDuckEvent, idempotencyKey: String) throws -> URLRequest {
        var request = URLRequest(url: options.baseURL.appendingPathComponent("v1/events"))
        request.httpMethod = "POST"
        request.timeoutInterval = options.timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(options.apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        request.setValue("LogDuck-Swift/\(logDuckSDKVersion)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try compactJSON(Payload(event: event, source: options.source))
        return request
    }

    /// The wire payload. Absent fields are omitted rather than sent as null, so
    /// it stays honest about what the caller actually set — which `JSONEncoder`
    /// does for `nil` optionals by default.
    private struct Payload: Encodable {
        let type: String
        let source: String
        let subject: String?
        let sessionid: String?
        let message: String?
        let time: String?
        let data: [String: JSONValue]?
        let emoji: String?

        // The property name IS the wire name here, since Encodable uses it
        // verbatim. `sessionid` is lowercase because a CloudEvents extension
        // attribute name must be, and the server discards what it does not
        // recognise rather than erroring.
        init(event: LogDuckEvent, source: String) {
            self.type = event.type
            self.source = source
            self.subject = event.subject
            self.sessionid = event.sessionId
            self.message = event.message
            self.time = event.time.map(iso8601String(from:))
            self.data = event.data
            self.emoji = event.emoji
        }
    }

    /// The server requires 16-36 characters of `[A-Za-z0-9_-]`. A UUID is 36
    /// with hyphens, so it fits exactly.
    static func idempotencyKey() -> String {
        UUID().uuidString
    }

    // MARK: - Outcomes

    private func decode(_ data: Data) throws -> LogDuckResponse? {
        do {
            return try JSONDecoder().decode(LogDuckResponse.self, from: data)
        } catch {
            return try fail(
                LogDuckError("Failed to decode response: \(error)", status: 200),
                "event failed: could not decode response"
            )
        }
    }

    /// Throw or warn-and-return-nil, depending on `throwOnError`.
    private func fail(_ error: LogDuckError, _ warning: String) throws -> LogDuckResponse? {
        if options.throwOnError { throw error }
        logger.warn(warning)
        return nil
    }
}

/// How a request ended, once its retries are spent.
enum RequestOutcome {
    case succeeded(Data)
    case failed(LogDuckError, warning: String)
}

/// Performs a request, retrying as ``RetryPolicy`` decides.
///
/// Shared by the events client and the usage tracker so the two cannot drift
/// on what counts as retryable. The request is sent unchanged on a retry.
///
/// Throws only `CancellationError`, when the calling task is cancelled: that
/// is the caller's decision, so it is neither retried nor reported as a
/// network failure.
func performWithRetry(
    _ request: URLRequest,
    transport: LogDuckTransport,
    maxAttempts: Int,
    maxRetryDelay: TimeInterval,
    logger: LogDuckLogger
) async throws -> RequestOutcome {
    for attempt in 1...maxAttempts {
        try Task.checkCancellation()
        let decision: RetryDecision
        var payload = Data()

        do {
            let (data, response) = try await transport.perform(request)
            payload = data
            decision = RetryPolicy.decide(
                status: response.statusCode,
                retryAfterHeader: retryAfterHeader(from: response),
                body: String(data: data, encoding: .utf8) ?? "",
                attempt: attempt,
                maxAttempts: maxAttempts,
                maxRetryDelay: maxRetryDelay
            )
        } catch {
            // The transport's own error for a cancelled request is usually a
            // URLError(.cancelled); the task's state is what says whose it was.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            decision = RetryPolicy.decideTransportFailure(
                error: error,
                attempt: attempt,
                maxAttempts: maxAttempts
            )
        }

        switch decision {
        case .succeed:
            return .succeeded(payload)

        case let .retry(delay, reason):
            logger.warn(reason)
            if delay > 0 { try await sleep(seconds: delay) }
            continue

        case let .fail(error, warning):
            return .failed(error, warning: warning)
        }
    }

    // Unreachable: the last attempt always succeeds or fails.
    return .failed(LogDuckError("No attempt was made"), warning: "request failed")
}

/// `Task.sleep`, clamped: `UInt64(_:)` traps on a value it cannot hold, and
/// the delay can come from a server header and a caller's `maxRetryDelay`.
/// Throws `CancellationError` when the task is cancelled.
func sleep(seconds: TimeInterval) async throws {
    let clamped = min(max(seconds.isNaN ? 0 : seconds, 0), 24 * 60 * 60)
    try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
}

private func retryAfterHeader(from response: HTTPURLResponse) -> String? {
    // allHeaderFields is case-sensitive on Linux, where the convenience
    // accessor that handles this does not exist.
    #if canImport(FoundationNetworking)
        for (key, value) in response.allHeaderFields {
            if (key as? String)?.lowercased() == "retry-after" { return value as? String }
        }
        return nil
    #else
        return response.value(forHTTPHeaderField: "Retry-After")
    #endif
}

/// The default transport.
///
/// Built on `dataTask` rather than `URLSession.data(for:)` because the latter
/// needs iOS 15 / macOS 12, and this package supports iOS 13.
public struct URLSessionTransport: LogDuckTransport {
    let session: URLSession

    /// `timeout` bounds each request twice: as the longest silence between
    /// packets (`timeoutIntervalForRequest`) and as the longest the whole
    /// request may take (`timeoutIntervalForResource`). The first alone let a
    /// response that trickled in run far past it.
    public init(timeout: TimeInterval = 30) {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        self.session = URLSession(configuration: configuration)
    }

    /// Uses `session` as it is, timeouts included.
    public init(session: URLSession) {
        self.session = session
    }

    /// Cancelling the calling task cancels the request.
    public func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handle = CancellableTask()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        continuation.resume(
                            throwing: LogDuckError("Response was not HTTP")
                        )
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), http))
                }
                handle.attach(task)
                task.resume()
            }
        } onCancel: {
            handle.cancel()
        }
    }
}

/// The data task, held where the cancellation handler can reach it.
///
/// The handler can run before the task exists — the caller may already be
/// cancelled — so a cancel that arrives first is remembered and applied on
/// attach. A cancelled task still calls its completion handler, with
/// `URLError(.cancelled)`, so the continuation is always resumed.
private final class CancellableTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func attach(_ task: URLSessionTask) {
        lock.lock()
        let cancelNow = cancelled
        if !cancelNow { self.task = task }
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

/// JSON as the server's `JSON.stringify` writes it: no whitespace, and `/` left
/// unescaped (Foundation writes `\/` by default), so a byte count here matches
/// the one the server's limits are measured in.
func compactJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return try encoder.encode(value)
}

/// Built per call rather than cached in a global.
///
/// `ISO8601DateFormatter` is a class with mutable state, so a shared instance
/// is not `Sendable` — an error in the Swift 6 language mode, and a real data
/// race if two threads format at once. It runs for an event with an explicit
/// `time` and once per usage hit — at most a few a second, which costs nothing
/// next to the HTTP request that follows.
func iso8601String(from date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}
