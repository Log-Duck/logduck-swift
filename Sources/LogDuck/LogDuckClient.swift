import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The version reported in the `User-Agent` header. Kept in step with the git
/// tag by the release workflow, which fails if the two disagree.
let logDuckSDKVersion = "0.1.0"

/// How the client performs a request. Injectable so tests need no network.
public protocol LogDuckTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Sends events to LogDuck.
///
/// ```swift
/// let logduck = LogDuckClient(apiKey: "ld_...", source: "ios-app")
/// _ = try? await logduck.send(LogDuckEvent(type: "user.signup", subject: "user_42"))
/// ```
///
/// One instance is enough for a process — it holds no per-request state.
public final class LogDuckClient: Sendable {
    private let apiKey: String
    private let source: String
    private let throwOnError: Bool
    private let retryEnabled: Bool
    private let maxRetryDelay: TimeInterval
    private let timeout: TimeInterval
    private let baseURL: URL
    private let transport: LogDuckTransport
    private let logger: LogDuckLogger
    /// Why no request can be sent, or `nil`.
    private let configurationProblem: String?
    private let defaultUserId: LockedUserId

    /// The user id for later events that set none of their own: set it at
    /// sign-in, and to `nil` at sign-out. Not for a server that handles several
    /// users, where it would put one person's id on another's events.
    public var userId: String? {
        get { defaultUserId.value }
        set { defaultUserId.value = newValue }
    }

    /// Creates the client. Only `apiKey` and `source` are required.
    ///
    /// - Parameters:
    ///   - apiKey: Your LogDuck API key; it starts with `ld_`. Surrounding
    ///     whitespace is trimmed. A key that is empty or holds
    ///     anything but printable ASCII makes every send fail without a request.
    ///   - source: The app or service sending events (max 200), attached to
    ///     every event.
    ///   - userId: The user id for events that set none of their own (max
    ///     128), for an app with one signed-in user. Change it with
    ///     ``userId``. Leave it unset on a server that handles several users,
    ///     and set ``LogDuckEvent/userId`` on each event instead.
    ///   - throwOnError: When false, errors are logged and ``send(_:)``
    ///     returns `nil`; when true they are thrown as ``LogDuckError``. Off by
    ///     default because a logging SDK that throws can take down the code it
    ///     was only meant to observe.
    ///   - retryEnabled: Retry once on a 5xx, a network error or a rate limit.
    ///   - maxRetryDelay: The longest to wait, in seconds, before retrying a
    ///     rate-limited (429) request. The server may ask for up to 60; past
    ///     this cap the client gives up at once, and the failure carries
    ///     ``LogDuckError/retryAfter`` so the event can be queued.
    ///   - timeout: The longest one attempt may take, start to finish, in
    ///     seconds. A send never blocks longer than `timeout + maxRetryDelay`,
    ///     retry included, whatever the transport. Zero or infinity means no
    ///     limit.
    ///   - baseURL: Override only for a self-hosted deployment or in tests.
    ///     An absolute `https` URL; plain `http` only for `localhost`,
    ///     `127.0.0.1` and `::1`. Anything else makes every send fail without a
    ///     request.
    ///   - transport: Swap the HTTP layer, mainly for tests.
    ///   - logger: Where warnings go.
    public init(
        apiKey: String,
        source: String,
        userId: String? = nil,
        throwOnError: Bool = false,
        retryEnabled: Bool = true,
        maxRetryDelay: TimeInterval = 10,
        timeout: TimeInterval = 30,
        baseURL: URL = URL(string: "https://api.logduck.com")!,
        transport: LogDuckTransport? = nil,
        logger: LogDuckLogger = PrintLogger()
    ) {
        // A key pasted from a dashboard or read from a file often carries a
        // newline, which no header can hold.
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.source = source
        self.throwOnError = throwOnError
        self.retryEnabled = retryEnabled
        self.maxRetryDelay = maxRetryDelay
        self.timeout = timeout
        self.baseURL = baseURL
        self.transport = transport ?? URLSessionTransport(timeout: timeout)
        self.logger = logger
        self.defaultUserId = LockedUserId(userId)
        self.configurationProblem = Self.apiKeyProblem(self.apiKey) ?? Self.baseURLProblem(baseURL)

        if let configurationProblem {
            logger.warn("\(configurationProblem) - all requests will fail")
        }
        if source.isEmpty {
            logger.warn("source is not configured - all requests will fail")
        }
    }

    /// Never names the key: a message that quoted it would put it in a log.
    static func apiKeyProblem(_ key: String) -> String? {
        if key.isEmpty { return "API key is not configured" }
        let printable = key.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
        return printable ? nil : "API key is invalid"
    }

    /// An absolute http(s) URL with a host. Plain http only for this machine:
    /// anywhere else it would send the key in the clear.
    static func baseURLProblem(_ url: URL) -> String? {
        let scheme = url.scheme?.lowercased()
        guard let host = url.host?.lowercased(), !host.isEmpty, scheme == "https" || scheme == "http" else {
            return "baseURL is not an absolute http(s) URL"
        }
        if scheme == "http", !["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) {
            return "baseURL must use https unless it is localhost"
        }
        return nil
    }

    // MARK: - Configuration

    /// Checks the configuration without sending anything.
    ///
    /// Returns `false` and logs a warning for each problem, which makes it
    /// useful as a startup assertion.
    @discardableResult
    public func validateConfiguration() -> Bool {
        var valid = true

        if let problem = Self.apiKeyProblem(apiKey) {
            logger.warn("validation failed: \(problem)")
            valid = false
        } else if !apiKey.hasPrefix("ld_") {
            logger.warn("validation failed: API key must start with 'ld_'")
            valid = false
        }

        if source.isEmpty {
            logger.warn("validation failed: source is not configured")
            valid = false
        } else if source.utf16.count > Limits.source {
            logger.warn("validation failed: source exceeds \(Limits.source) characters")
            valid = false
        }

        if (userId?.utf16.count ?? 0) > Limits.userId {
            logger.warn("validation failed: default userId exceeds \(Limits.userId) characters")
            valid = false
        }

        if let problem = Self.baseURLProblem(baseURL) {
            logger.warn("validation failed: \(problem)")
            valid = false
        }

        return valid
    }

    // MARK: - Sending

    /// Sends one event.
    ///
    /// Returns the created event, or `nil` when the send failed and
    /// `throwOnError` is off (the default). Throws a ``LogDuckError`` only
    /// when that option is on.
    ///
    /// Cancelling the calling task is the exception: it stops the request in
    /// flight or the wait before a retry, and `send` throws `CancellationError`
    /// whatever `throwOnError` says — cancellation is the caller's own
    /// decision, not a failure to hide from it.
    @discardableResult
    public func send(_ event: LogDuckEvent) async throws -> LogDuckResponse? {
        if let problem = configurationProblem {
            return try fail(LogDuckError(problem, status: 400), "configuration invalid: \(problem)")
        }
        // Read once: another thread may change the default during the send.
        let defaultUserId = userId
        if let problem = validate(event, defaultUserId: defaultUserId) {
            return try fail(LogDuckError(problem, status: 400), "validation failed: \(problem)")
        }

        let request: URLRequest
        let dataBytes: Int
        do {
            dataBytes = try event.data.map { try compactJSON($0).count } ?? 0
            // One key for the whole call, reused across retries: that is what
            // makes a retry safe, since the server deduplicates on it.
            request = try buildRequest(for: event, defaultUserId: defaultUserId, idempotencyKey: Self.idempotencyKey())
        } catch {
            // A non-finite Double is the usual cause: JSON has no NaN.
            return try fail(
                LogDuckError("Failed to encode event: \(error)", status: 400),
                "validation failed: could not encode the event: \(error)"
            )
        }

        if dataBytes > Limits.dataBytes {
            let problem = "data is \(dataBytes) bytes as JSON; the limit is \(Limits.dataBytes)"
            return try fail(LogDuckError(problem, status: 400), "validation failed: \(problem)")
        }

        // The fields' own limits are in code units, and one escaped control
        // character is six bytes, so together they can still pass the
        // server's cap on the whole body.
        let bodyBytes = request.httpBody?.count ?? 0
        if bodyBytes > Limits.bodyBytes {
            let problem = "event is \(bodyBytes) bytes as JSON; the limit is \(Limits.bodyBytes)"
            return try fail(
                LogDuckError(problem, status: 413, code: "PAYLOAD_TOO_LARGE"),
                "validation failed: \(problem)"
            )
        }

        let outcome = try await performWithRetry(
            request,
            transport: transport,
            maxAttempts: retryEnabled ? 2 : 1,
            timeout: timeout,
            maxRetryDelay: maxRetryDelay,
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
        static let emoji = 32
        static let userId = 128
        static let placeName = 100
        /// Bytes, not code units: the server measures `data` as compact UTF-8
        /// JSON. 56 KiB of the 64 KiB body cap, leaving room for the rest.
        static let dataBytes = 56 * 1024
        /// The server refuses a request body over this with a 413.
        static let bodyBytes = 64 * 1024
    }

    private func validate(_ event: LogDuckEvent, defaultUserId: String?) -> String? {
        if event.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "type is required"
        }
        if event.type.utf16.count > Limits.type { return "type exceeds \(Limits.type) characters" }
        if !Self.isValidType(event.type) {
            return "type may contain only letters, digits, underscores and dots, and must start with a letter"
        }
        if source.isEmpty { return "source is not configured" }
        if source.utf16.count > Limits.source {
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
        if let userId = event.userId, userId.utf16.count > Limits.userId {
            return "userId exceeds \(Limits.userId) characters"
        }
        if event.userId == nil, (defaultUserId?.utf16.count ?? 0) > Limits.userId {
            return "default userId exceeds \(Limits.userId) characters"
        }
        return Self.locationProblem(event)
    }

    /// The server's rule, `^[a-z][a-z0-9_.]*$`, before it lowercases the type.
    private static func isValidType(_ type: String) -> Bool {
        guard let first = type.utf8.first, isLetter(first) else { return false }
        return type.utf8.allSatisfy {
            isLetter($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: ".")
        }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }

    /// What is wrong with where the event says its user is, or `nil`. The
    /// server's rules.
    private static func locationProblem(_ event: LogDuckEvent) -> String? {
        // The format is left to the server: Foundation has no parser for it.
        if let userIp = event.userIp, !hasVisibleCharacter(userIp) {
            return "userIp must not be blank; leave it out instead"
        }
        if let country = event.userCountry, country.utf8.count != 2 || !country.utf8.allSatisfy(isLetter) {
            return "userCountry must be a two-letter ISO 3166-1 code, e.g. \"NO\""
        }
        for (field, name) in [("userRegion", event.userRegion), ("userCity", event.userCity)] {
            guard let name else { continue }
            if !hasVisibleCharacter(name) { return "\(field) must not be blank; leave it out instead" }
            if name.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count > Limits.placeName {
                return "\(field) exceeds \(Limits.placeName) characters"
            }
            if event.userCountry == nil { return "userCountry is required with \(field)" }
        }
        if (event.userLatitude == nil) != (event.userLongitude == nil) {
            return "userLatitude and userLongitude must be set together"
        }
        // Written so that NaN fails too.
        if let latitude = event.userLatitude, !(abs(latitude) <= 90) {
            return "userLatitude must be between -90 and 90"
        }
        if let longitude = event.userLongitude, !(abs(longitude) <= 180) {
            return "userLongitude must be between -180 and 180"
        }
        return nil
    }

    /// A name with none looks empty, so the server refuses it.
    private static func hasVisibleCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x200B...0x200D, 0x2060, 0xFEFF: return false
            default: return !scalar.properties.isWhitespace
            }
        }
    }

    private func buildRequest(
        for event: LogDuckEvent,
        defaultUserId: String?,
        idempotencyKey: String
    ) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/events"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        request.setValue("LogDuck-Swift/\(logDuckSDKVersion)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try compactJSON(
            Payload(event: event, source: source, defaultUserId: defaultUserId)
        )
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
        let userid: String?
        let userip: String?
        let usercountry: String?
        let userregion: String?
        let usercity: String?
        let userlat: String?
        let userlon: String?

        // The property name IS the wire name here, since Encodable uses it
        // verbatim. `sessionid` is lowercase because a CloudEvents extension
        // attribute name must be, and the server discards what it does not
        // recognise rather than erroring.
        init(event: LogDuckEvent, source: String, defaultUserId: String?) {
            self.type = event.type
            self.source = source
            self.subject = event.subject
            self.sessionid = event.sessionId
            self.message = event.message
            self.time = event.time.map(iso8601String(from:))
            self.data = event.data
            self.emoji = event.emoji
            // Nil falls back to the default; empty is how an event says it has
            // no user.
            let userId = event.userId ?? defaultUserId
            self.userid = userId?.isEmpty == true ? nil : userId
            self.userip = event.userIp
            self.usercountry = event.userCountry
            self.userregion = event.userRegion
            self.usercity = event.userCity
            self.userlat = event.userLatitude.map(Self.coordinate)
            self.userlon = event.userLongitude.map(Self.coordinate)
        }

        /// Two decimals, about 1 km: what the server keeps. Rounding here means
        /// an exact position never leaves the app. A string because CloudEvents
        /// has no decimal type.
        private static func coordinate(_ degrees: Double) -> String {
            String(format: "%.2f", degrees)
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
        if throwOnError { throw error }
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
/// The whole call has a budget of `timeout + maxRetryDelay`, as in the .NET
/// client: each attempt gets `timeout` or what is left of the budget, whichever
/// is less, and a retry happens only when its wait ends before the budget does.
/// A non-positive or infinite `timeout` means no limit at all.
///
/// Throws only `CancellationError`, when the calling task is cancelled: that
/// is the caller's decision, so it is neither retried nor reported as a
/// network failure.
func performWithRetry(
    _ request: URLRequest,
    transport: LogDuckTransport,
    maxAttempts: Int,
    timeout: TimeInterval,
    maxRetryDelay: TimeInterval,
    logger: LogDuckLogger
) async throws -> RequestOutcome {
    let limited = timeout.isFinite && timeout > 0
    let budget = limited ? timeout + max(maxRetryDelay.isNaN ? 0 : maxRetryDelay, 0) : .infinity
    let started = ProcessInfo.processInfo.systemUptime
    func elapsed() -> TimeInterval { ProcessInfo.processInfo.systemUptime - started }

    for attempt in 1...maxAttempts {
        try Task.checkCancellation()
        let decision: RetryDecision
        var payload = Data()
        let fits: (TimeInterval) -> Bool = { wait in elapsed() + wait < budget }

        do {
            var request = request
            var attemptTimeout = TimeInterval.infinity
            if limited {
                attemptTimeout = min(timeout, budget - elapsed())
                // Never reached on the first attempt, and a retry is only made
                // when its wait fits; this guards the arithmetic.
                if attemptTimeout <= 0 { throw LogDuckError("Request timed out") }
                request.timeoutInterval = attemptTimeout
            }
            let (data, response) = try await performAttempt(request, transport: transport, timeout: attemptTimeout)
            payload = data
            decision = RetryPolicy.decide(
                status: response.statusCode,
                retryAfterHeader: retryAfterHeader(from: response),
                body: String(data: data, encoding: .utf8) ?? "",
                attempt: attempt,
                maxAttempts: maxAttempts,
                maxRetryDelay: maxRetryDelay,
                fits: fits
            )
        } catch {
            // The transport's own error for a cancelled request is usually a
            // URLError(.cancelled); the task's state is what says whose it was.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            decision = RetryPolicy.decideTransportFailure(
                error: error,
                attempt: attempt,
                maxAttempts: maxAttempts,
                fits: fits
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

/// One attempt, ended with `LogDuckError("Request timed out")` once `timeout` passes.
///
/// The limit is enforced here and not left to the transport, so it holds for
/// one passed to the client too, and covers the whole attempt — connecting,
/// the headers and the body. It returns at the deadline even if the transport
/// ignores the cancellation it is then sent.
func performAttempt(
    _ request: URLRequest,
    transport: LogDuckTransport,
    timeout: TimeInterval
) async throws -> (Data, HTTPURLResponse) {
    guard timeout.isFinite else { return try await transport.perform(request) }
    let race = AttemptRace()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.start(
                continuation,
                work: Task { try await transport.perform(request) },
                timer: Task {
                    try await sleep(seconds: timeout)
                    race.finish(.failure(LogDuckError("Request timed out")))
                }
            )
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// The default user id, which the app may change from any thread.
private final class LockedUserId: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    init(_ value: String?) { stored = value }

    var value: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            stored = newValue
        }
    }
}

/// Resumes the attempt's continuation exactly once: with the transport's
/// answer, the timeout, or the caller's cancellation, whichever comes first.
/// The losers are cancelled.
private final class AttemptRace: @unchecked Sendable {
    typealias Answer = Result<(Data, HTTPURLResponse), Error>

    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var work: Task<(Data, HTTPURLResponse), Error>?
    private var timer: Task<Void, Error>?
    private var started = false
    /// An answer that arrived before `start` — a caller already cancelled.
    private var early: Answer?

    func start(
        _ continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>,
        work: Task<(Data, HTTPURLResponse), Error>,
        timer: Task<Void, Error>
    ) {
        lock.lock()
        started = true
        let early = self.early
        if early == nil {
            self.continuation = continuation
            self.work = work
            self.timer = timer
        }
        lock.unlock()

        if let early {
            work.cancel()
            timer.cancel()
            continuation.resume(with: early)
            return
        }
        Task {
            let answer: Answer
            do { answer = .success(try await work.value) } catch { answer = .failure(error) }
            self.finish(answer)
        }
    }

    func finish(_ answer: Answer) {
        lock.lock()
        guard let continuation else {
            if !started, early == nil { early = answer }
            lock.unlock()
            return
        }
        self.continuation = nil
        let work = self.work
        let timer = self.timer
        lock.unlock()

        work?.cancel()
        timer?.cancel()
        continuation.resume(with: answer)
    }
}

/// `Task.sleep`, clamped: `UInt64(_:)` traps on a value it cannot hold, and
/// the delay can come from a server header and a caller's `maxRetryDelay`.
/// Throws `CancellationError` when the task is cancelled.
func sleep(seconds: TimeInterval) async throws {
    let clamped = min(max(seconds.isNaN ? 0 : seconds, 0), 24 * 60 * 60)
    try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
}

func retryAfterHeader(from response: HTTPURLResponse) -> String? {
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
        let timeout = Self.accepted(timeout)
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        self.session = URLSession(
            configuration: configuration, delegate: RefuseRedirects.shared, delegateQueue: nil)
    }

    /// Uses `session` as it is, timeouts and redirect handling included.
    init(session: URLSession) {
        self.session = session
    }

    /// A limit every `URLSession` can count. On Linux it is cut to whole
    /// seconds, so half a second would be none and infinity a crash. The client
    /// keeps the exact time itself, so here it only has to be no shorter.
    static func accepted(_ timeout: TimeInterval) -> TimeInterval {
        let longest: TimeInterval = 24 * 60 * 60
        guard timeout > 0 else { return longest }  // Zero means no limit; NaN fails this too.
        return min(timeout.rounded(.up), longest)
    }

    /// Cancelling the calling task cancels the request.
    public func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.timeoutInterval = Self.accepted(request.timeoutInterval)
        let prepared = request
        let handle = CancellableTask()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: prepared) { data, response, error in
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

/// Refuses every redirect, so the 3xx itself is the response. The API never
/// redirects, and following one would hand `X-API-Key` to wherever it points.
final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    static let shared = RefuseRedirects()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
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
