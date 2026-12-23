import Foundation

/// Thrown when a request fails and ``LogDuckOptions/throwOnError`` is enabled.
///
/// When it is not (the default), the same value is passed to the configured
/// logger so the detail is still available.
public struct LogDuckError: Error, Sendable {
    public let message: String

    /// HTTP status, or `nil` when the request never got a response.
    public let status: Int?

    /// Raw response body, when there was one.
    public let body: String?

    /// Set on a 429: how long the server asked us to wait.
    ///
    /// Present so the application can queue the event and send it later rather
    /// than drop it — the client itself refuses to block for a full rate-limit
    /// window.
    ///
    /// For `EVENT_CAP_EXCEEDED` it is the time until the billing cycle resets,
    /// and `nil` when the server did not say. Both are lower bounds.
    public let retryAfter: TimeInterval?

    /// The server's `error.code`, e.g. `VALIDATION_ERROR`, `RATE_LIMIT_ERROR`,
    /// `EVENT_CAP_EXCEEDED` or `PAYLOAD_TOO_LARGE`. `nil` when the request got
    /// no response, the response carried no code, or the client refused the
    /// event itself — except for a body over 64 KiB, which the client refuses
    /// with `PAYLOAD_TOO_LARGE` as the server would.
    public let code: String?

    public init(
        _ message: String,
        status: Int? = nil,
        body: String? = nil,
        retryAfter: TimeInterval? = nil,
        code: String? = nil
    ) {
        self.message = message
        self.status = status
        self.body = body
        self.retryAfter = retryAfter
        self.code = code
    }
}

extension LogDuckError: LocalizedError {
    public var errorDescription: String? { message }
}

extension LogDuckError: CustomStringConvertible {
    public var description: String {
        var parts = ["LogDuckError: \(message)"]
        if let status { parts.append("status: \(status)") }
        if let code { parts.append("code: \(code)") }
        if let retryAfter { parts.append("retryAfter: \(retryAfter)s") }
        return parts.joined(separator: ", ")
    }
}
