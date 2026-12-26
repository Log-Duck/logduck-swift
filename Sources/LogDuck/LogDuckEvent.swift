import Foundation

/// An event to send to LogDuck.
public struct LogDuckEvent: Sendable {
    /// What happened, e.g. `user.signup` (required, max 100 characters).
    ///
    /// Every length limit on an event counts UTF-16 code units, as the server
    /// does: most emoji count as two, and some as more.
    ///
    /// Letters, digits, underscores and dots, starting with a letter. Anything
    /// else, such as a hyphen, is refused before it is sent. The server
    /// lowercases it.
    public var type: String

    /// What the event happened to, e.g. an order id (max 500). The person who
    /// acted goes in ``userId``.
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

    /// The end user who acted, as your own id for them (max 128). Use an
    /// opaque id rather than an email address. Overrides
    /// ``LogDuckClient/userId``; an empty string sends no user id at all.
    public var userId: String?

    /// The end user's IPv4 or IPv6 address, for a server that sends events on
    /// their behalf: without it, or one of the fields below, the event is
    /// placed where the server is. LogDuck looks the location up and does not
    /// store the address. Leave it out in an app on the user's own device,
    /// where LogDuck already sees it. Ignored when a field below is set.
    public var userIp: String?

    /// ISO 3166-1 alpha-2 code, e.g. `NO`. Required with ``userRegion`` or
    /// ``userCity``.
    public var userCountry: String?

    /// State, province or region, by name (max 100).
    public var userRegion: String?

    /// City, by name (max 100).
    public var userCity: String?

    /// Decimal degrees, -90 to 90, together with ``userLongitude``. Sent
    /// rounded to 2 decimals, about 1 km.
    public var userLatitude: Double?

    /// Decimal degrees, -180 to 180, together with ``userLatitude``. Sent
    /// rounded to 2 decimals.
    public var userLongitude: Double?

    public init(
        type: String,
        subject: String? = nil,
        sessionId: String? = nil,
        message: String? = nil,
        time: Date? = nil,
        data: [String: JSONValue]? = nil,
        emoji: String? = nil,
        userId: String? = nil,
        userIp: String? = nil,
        userCountry: String? = nil,
        userRegion: String? = nil,
        userCity: String? = nil,
        userLatitude: Double? = nil,
        userLongitude: Double? = nil
    ) {
        self.type = type
        self.subject = subject
        self.sessionId = sessionId
        self.message = message
        self.time = time
        self.data = data
        self.emoji = emoji
        self.userId = userId
        self.userIp = userIp
        self.userCountry = userCountry
        self.userRegion = userRegion
        self.userCity = userCity
        self.userLatitude = userLatitude
        self.userLongitude = userLongitude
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
