import Foundation

/// An event to send to LogDuck.
public struct LogDuckEvent: Sendable {
    /// What happened, e.g. `user.signup` (required, max 100 characters).
    ///
    /// Every length limit on an event counts UTF-16 code units, as the server
    /// does: most emoji count as two, and some as more.
    ///
    /// The server lowercases this and requires it to match
    /// `^[a-z][a-z0-9_.]*$` — letters, digits, underscores and dots, starting
    /// with a letter. A hyphen is rejected with a 400.
    public var type: String

    /// The resource the event is about, e.g. a user or order id (max 500).
    public var subject: String?

    /// Groups related events within a session (max 256).
    ///
    /// Sent as `sessionid`: a CloudEvents extension attribute name must be
    /// lowercase alphanumeric, so the wire name differs from this one.
    public var sessionId: String?

    /// Human-readable summary of the event (max 500 characters).
    ///
    /// This is what a push notification shows. Without it the body falls back
    /// to listing the first few `data` keys.
    public var message: String?

    /// When it happened. Defaults to server time if unset.
    public var time: Date?

    /// Arbitrary JSON payload, at most 56 KiB (57,344 bytes) as compact UTF-8
    /// JSON. A larger one is refused before it is sent.
    public var data: [String: JSONValue]?

    /// Shown alongside the event in the dashboard (max 10 characters).
    public var emoji: String?

    public init(
        type: String,
        subject: String? = nil,
        sessionId: String? = nil,
        message: String? = nil,
        time: Date? = nil,
        data: [String: JSONValue]? = nil,
        emoji: String? = nil
    ) {
        self.type = type
        self.subject = subject
        self.sessionId = sessionId
        self.message = message
        self.time = time
        self.data = data
        self.emoji = emoji
    }
}

/// What LogDuck returns for an accepted event.
public struct LogDuckResponse: Sendable, Decodable {
    public let success: Bool
    public let eventId: String
    public let time: String

    /// Top-level fields the server did not recognise and stored the event
    /// without, or `nil` when there were none. The client logs a warning the
    /// first time it sees any.
    public let ignoredFields: [String]?
}

/// Any value that survives a round trip through JSON.
///
/// Swift has no `Any`-shaped type that is both `Sendable` and `Encodable`, and
/// `[String: Any]` would force the client to be non-`Sendable` — which in turn
/// would make it unusable from a concurrent context without warnings. Spelling
/// the cases out keeps the payload strongly typed all the way to the wire.
public enum JSONValue: Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object([String: JSONValue])
}

// Literal conformances, so a payload reads like the JSON it becomes:
//
//     ["total": 4999, "currency": "NOK", "gift": false]

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    /// A key written twice keeps its last value, as in a JSON object, rather
    /// than trapping: a logging SDK must not crash the app over a typo.
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

extension JSONValue: Encodable {
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
