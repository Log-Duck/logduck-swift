import Foundation

/// What to do about a response.
///
/// Kept apart from the client so the rules — what counts as retryable, how long
/// to wait, which error to surface — can be tested without any networking.
enum RetryDecision: Equatable {
    /// The response is a 2xx; the caller decodes the body.
    case succeed
    /// Wait, then send the same request again.
    case retry(delay: TimeInterval, reason: String)
    /// Give up.
    case fail(error: LogDuckError, warning: String)

    static func == (lhs: RetryDecision, rhs: RetryDecision) -> Bool {
        switch (lhs, rhs) {
        case (.succeed, .succeed):
            return true
        case let (.retry(l, _), .retry(r, _)):
            return l == r
        case let (.fail(l, _), .fail(r, _)):
            return l.status == r.status && l.retryAfter == r.retryAfter && l.code == r.code
        default:
            return false
        }
    }
}

enum RetryPolicy {
    /// Delay before retrying a 5xx or a network failure.
    static let transientRetryDelay: TimeInterval = 1

    /// The server rate-limits in fixed one-minute windows, so a missing or
    /// unparseable `Retry-After` cannot mean less than a full window. Assume
    /// the maximum rather than retrying immediately and adding load to a server
    /// that just asked us to back off.
    static let retryAfterFallback: TimeInterval = 60

    /// The longest `Retry-After` taken at its word: a year. An absurd value
    /// would trap when converted to `Int` for a message.
    static let retryAfterMax: TimeInterval = 365 * 24 * 60 * 60

    static func decide(
        status: Int,
        retryAfterHeader: String?,
        body: String,
        attempt: Int,
        maxAttempts: Int,
        maxRetryDelay: TimeInterval,
        fits: (TimeInterval) -> Bool = { _ in true }
    ) -> RetryDecision {
        if (200..<300).contains(status) {
            return .succeed
        }

        let server = ServerErrorBody(body)

        // The monthly cap clears only when the billing cycle does, so neither
        // retrying nor waiting can help. Retry-After, when sent, is the time to
        // the reset: surfaced as-is, never replaced by the rate-limit fallback,
        // because a guessed minute would have the caller retry into the same
        // refusal.
        if status == 429, server.code == eventCapCode {
            var message = "Monthly event cap reached for this project"
            if let resetsAt = server.resetsAt { message += "; resets at \(resetsAt)" }
            return .fail(
                error: LogDuckError(
                    message,
                    status: status,
                    body: body,
                    retryAfter: retryAfterIfPresent(retryAfterHeader),
                    code: server.code
                ),
                warning: "event dropped: \(message.prefix(1).lowercased())\(message.dropFirst())"
            )
        }

        // 429 is the one 4xx worth retrying: the server tells us when its
        // window resets, and the unchanged Idempotency-Key makes it safe.
        if status == 429 {
            let retryAfter = parseRetryAfter(retryAfterHeader)

            if attempt < maxAttempts, retryAfter <= maxRetryDelay, fits(retryAfter) {
                return .retry(
                    delay: retryAfter,
                    reason: "rate limited, retrying in \(Int(retryAfter))s"
                )
            }

            // Out of attempts, or the wait is longer than a caller should be
            // blocked for. Surface retryAfter so the event can be queued.
            return .fail(
                error: LogDuckError(
                    "Rate limit exceeded. Retry after \(Int(retryAfter))s.",
                    status: status,
                    body: body,
                    retryAfter: retryAfter,
                    code: server.code
                ),
                warning: "event dropped: rate limit exceeded, retry after \(Int(retryAfter))s"
            )
        }

        // Any other 4xx is our fault and will fail identically next time. A
        // 3xx or 1xx is no better: the API never redirects, so one means a
        // wrong baseURL or a proxy, and repeating the request changes nothing.
        if !(500..<600).contains(status) {
            let message = server.message ?? clientErrorMessage(status)
            return .fail(
                error: LogDuckError(message, status: status, body: body, code: server.code),
                warning: "event failed: \(message)"
            )
        }

        if attempt < maxAttempts, fits(transientRetryDelay) {
            return .retry(
                delay: transientRetryDelay,
                reason: "request failed with status \(status), retrying"
            )
        }

        var message = "Request failed with status \(status) after \(attempts(attempt))"
        if let detail = server.message { message += ": \(detail)" }
        return .fail(
            error: LogDuckError(message, status: status, body: body, code: server.code),
            warning: "event failed after \(attempts(attempt))"
        )
    }

    /// Classifies a network failure — no response ever arrived.
    static func decideTransportFailure(
        error: Error,
        attempt: Int,
        maxAttempts: Int,
        fits: (TimeInterval) -> Bool = { _ in true }
    ) -> RetryDecision {
        if attempt < maxAttempts, fits(transientRetryDelay) {
            return .retry(
                delay: transientRetryDelay,
                reason: "request failed (\(error.localizedDescription)), retrying"
            )
        }

        return .fail(
            error: LogDuckError(
                "\(error.localizedDescription) (after \(attempts(attempt)))"
            ),
            warning: "event failed after \(attempts(attempt))"
        )
    }

    private static func attempts(_ count: Int) -> String {
        count == 1 ? "1 attempt" : "\(count) attempts"
    }

    /// Seconds to wait, from either form the spec allows.
    ///
    /// `Retry-After` may be delta-seconds or an HTTP-date. Treating the date
    /// form as unparseable would fall back to a full minute and delay events
    /// that were only seconds from being sendable.
    static func parseRetryAfter(_ header: String?, now: Date = Date()) -> TimeInterval {
        retryAfterIfPresent(header, now: now) ?? retryAfterFallback
    }

    /// Seconds to wait, or `nil` when the header is absent or unreadable.
    static func retryAfterIfPresent(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else {
            return nil
        }

        if let seconds = TimeInterval(header), seconds.isFinite {
            return min(max(0, seconds), retryAfterMax)
        }

        if let date = httpDate(from: header) {
            return min(max(0, date.timeIntervalSince(now)), retryAfterMax)
        }

        return nil
    }

    /// `error.code` the server sends when the project's monthly cap is spent.
    static let eventCapCode = "EVENT_CAP_EXCEEDED"

    /// Used only when the response carries no `error.message` of its own.
    private static func clientErrorMessage(_ status: Int) -> String {
        switch status {
        case 400: return "Validation error"
        case 401: return "API key missing, invalid, expired or revoked"
        case 403: return "Refused: the project or environment is archived, or this key does not allow this origin"
        case 413: return "Payload too large"
        default: return "Request failed with status \(status)"
        }
    }
}

/// The server's error body, `{"error": {"code", "message", "details"}}`.
///
/// Every field is optional: a proxy or load balancer in front of the API can
/// answer with HTML or nothing at all, and that must read as "no detail", not
/// as a failure of its own.
struct ServerErrorBody {
    var code: String?
    var message: String?
    var resetsAt: String?

    init(_ body: String) {
        guard
            let data = body.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = root["error"] as? [String: Any]
        else { return }

        code = (error["code"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        message = (error["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        resetsAt = (error["details"] as? [String: Any])?["resetsAt"] as? String
    }
}

/// Parses RFC 1123, the only `Retry-After` date form worth supporting.
///
/// The fixed locale is load-bearing: on a device set to a non-Gregorian
/// calendar, the default locale reads the month name as gibberish and the
/// header silently degrades to the full-minute fallback.
///
/// Built per call rather than cached in a global, because `DateFormatter` is a
/// class with mutable state and a shared instance is not `Sendable`. This runs
/// only for a 429 that carries a date rather than a number, which is rare.
private func httpDate(from header: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: header)
}
