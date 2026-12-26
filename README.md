# LogDuck Swift SDK

Official Swift SDK for [LogDuck](https://logduck.com) — send events from your
app and get notified about the ones that matter.

iOS 13+, iPadOS, Mac Catalyst, macOS 10.15+, tvOS 13+, watchOS 6+, visionOS 1+
and Linux. Swift 6.0 or later (Xcode 16); CI tests Swift 6.0 and the newest
release. No dependencies.

> **Beta.** The API may still change: until 1.1.0, a new minor version may contain
> breaking changes. The [changelog](CHANGELOG.md) lists them.

## Installation

Swift Package Manager, via Xcode (*File → Add Package Dependencies*) or
`Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Log-Duck/logduck-swift.git", .upToNextMinor(from: "0.1.0"))
]
```

A plain `from: "0.1.0"` would also accept 0.2.0, which may break your build while
the SDK is in beta. Versions 1.0.0 to 2.1.0 were pre-launch and are withdrawn;
don't use them.

## Quick start

Two settings are required: your API key, and a `source` naming the app sending
the event.

```swift
import LogDuck

let logduck = LogDuckClient(apiKey: "ld_your_key_here", source: "ios-app")

try await logduck.send(LogDuckEvent(type: "order.placed"))
```

That is the whole minimal setup. Create an API key in your project settings —
see [Authentication](https://logduck.com/docs#authentication).

`send` returns `nil` rather than throwing unless you ask it to, so when a failed
log line should never affect anything:

```swift
_ = try? await logduck.send(LogDuckEvent(type: "screen.viewed"))
```

The `_ =` is needed: `send` is `@discardableResult`, but `try?` wraps its result
in a second Optional and that attribute does not carry through, so without the
explicit discard the compiler warns.

## Every option

Only `apiKey` and `source` are required. The values below are the defaults you
get by omitting each one.

```swift
import Foundation
import LogDuck

let logduck = LogDuckClient(
    apiKey: "ld_your_key_here",                        // required — your key, starts with `ld_`
    source: "ios-app",                                 // required — which app sent this, max 200 chars
    userId: nil,                                       // optional — user id for events without one, see The end user
    throwOnError: false,                               // optional — true throws instead of returning nil
    retryEnabled: true,                                // optional — retry once on 5xx, network errors and 429
    maxRetryDelay: 10,                                 // optional — longest wait for a 429's Retry-After, seconds
    timeout: 30,                                       // optional — longest one attempt may take, seconds
    baseURL: URL(string: "https://api.logduck.com")!,  // optional — https only; http just for localhost
    transport: nil,                                    // optional — swap the HTTP layer, mainly for tests
    logger: PrintLogger()                              // optional — see Logging below
)

try await logduck.send(
    LogDuckEvent(
        type: "order.placed",                   // required — max 100 chars, naming rule below
        subject: "order_9127",                  // optional — what it happened to, max 500 chars
        sessionId: "sess_8f21c",                // optional — groups related events, max 256 chars
        message: "Order placed on the Pro plan", // optional — the push notification body, max 500 chars
        time: Date(),                           // optional — defaults to when the server received it
        data: ["total": 4999, "currency": "NOK"], // optional — see JSONValue below, max 56 KiB as JSON
        emoji: "🛒",                             // optional — shown next to the event, max 32 chars
        userId: "user_42"                       // optional — who did it, max 128 chars; more under The end user
    )
)
```

Lengths count UTF-16 code units, as the server does: most emoji count as two.
An event that breaks a limit is refused before it is sent, and so is one whose
whole request body would pass the server's 64 KiB.

**A send never blocks longer than `timeout + maxRetryDelay`** (40 s by
default), retry included: the retry gets only what is left of that budget, and
is not made when its wait would not fit. That holds for a transport you pass in
too.

Surrounding whitespace in `apiKey` is trimmed. A key that is then empty or
holds anything but printable ASCII, or a `baseURL` that is not https (plain http is
allowed for `localhost`, `127.0.0.1` and `::1`), is a configuration error:
`validateConfiguration()` reports it, and every `send` fails locally without
making a request.

One client is enough for a process. It is `Sendable`, so it can be held in a
`let` and used from any actor.

**`message` is what a push notification shows.** Without it the body falls back
to listing the first few `data` keys, which reads like `total: 4999, currency:
NOK` rather than "Order placed on the Pro plan".

**Wire names.** The event is a CloudEvents 1.0 document, and a CloudEvents
extension attribute name must be lowercase alphanumeric — so `sessionId` goes
out as `sessionid`. The SDK maps it for you; you only need this when comparing
against the raw HTTP API.

**Naming `type`:** letters, digits, `_` and `.`, starting with a letter. So
`order.placed` and `user.signup_completed` are fine; `order-placed` is refused
before it is sent. The server lowercases the type. Dots are the conventional
separator.

### Why `JSONValue` and not `[String: Any]`

Swift has no `Any`-shaped type that is both `Sendable` and `Encodable`, and
`[String: Any]` would make the client non-`Sendable` — unusable from a
concurrent context without warnings. `JSONValue` conforms to the literal
protocols, so a payload still reads like the JSON it becomes:

```swift
data: ["total": 4999, "currency": "NOK", "gift": false, "tags": ["new", "eu"]]
```

JSON has no `NaN` or infinity: an event with one in `data` is refused before it
is sent. Send an integer above 2^53 as a string: the server reads JSON numbers as
doubles and would round it.

The server answers 400 to an empty field name in `data`, one that starts and ends
with two underscores, more than 20 levels, and field names of over 1,300 bytes
together.

## The end user

An event can say who acted and where they are:

```swift
logduck.userId = "user_42"    // at sign-in; nil at sign-out

_ = try? await logduck.send(LogDuckEvent(type: "order.placed", subject: "order_9127"))
```

**`userId`** is your own id for the person who acted; `subject` is what it happened to. Use an opaque id, not an email address. The client's `userId`, also an option, applies to every event that sets none of its own. An event's own `userId` wins, and an empty one sends no user id. On a server that handles several users, leave the default unset and set it on each event. It is separate from `LogDuckUsage`'s `identify`.

**Where the user is.** An event from your server is otherwise placed where the server is. Send one of these:

- `userIp`: the user's address, for example the first address in `X-Forwarded-For`, without a port. LogDuck looks up the location and does not store the address. It is personal data, so your privacy notice should say that you send it. Leave it out in an app on the user's own device, where LogDuck already sees the address.
- `userCountry` (two-letter code), with `userRegion` and `userCity` by name. Add the region when the city's name is not unique in its country.
- `userLatitude` and `userLongitude`, together. They are rounded to 2 decimals, about 1 km, before they are sent.

If you set any of the last two, `userIp` is ignored.

## Errors

By default `send` **never throws**. It returns `nil` and logs a warning — a
logging SDK that throws can take down the code it was only meant to observe.

```swift
let result = try await logduck.send(LogDuckEvent(type: "order.placed"))

if result == nil {
    // The event did not reach LogDuck. A warning has already been logged.
}
```

Set `throwOnError: true` to get a `LogDuckError` instead. Note that `catch` only
sees anything when that option is on — with the default, the block below would
never run:

```swift
import Foundation
import LogDuck

let logduck = LogDuckClient(
    apiKey: "ld_your_key_here",
    source: "ios-app",
    throwOnError: true      // required, or the catch below never fires
)

// Your own queue — the SDK does not provide one.
struct QueuedEvent { let event: LogDuckEvent; let notBefore: Date }
var retryQueue: [QueuedEvent] = []

let event = LogDuckEvent(type: "order.placed", subject: "order_9127")

do {
    try await logduck.send(event)
} catch let error as LogDuckError {
    if let retryAfter = error.retryAfter {
        // Rate limited for longer than the client will wait — queue it rather than lose it.
        retryQueue.append(QueuedEvent(event: event, notBefore: Date().addingTimeInterval(retryAfter)))
    }
}
```

`LogDuckError` carries `message`, `status`, `code` (the server's `error.code`),
`body` and `retryAfter`. `message` is the server's own when it sent one, except on
a 429, where it says how long to wait.

| Status | `code` | Meaning |
|---|---|---|
| 400 | `VALIDATION_ERROR` | The event broke a rule; `message` names it |
| 401 | `AUTHENTICATION_ERROR` | API key missing, invalid, expired or revoked |
| 403 | `AUTHORIZATION_ERROR` | Project or environment archived, or the key does not allow this origin |
| 413 | `PAYLOAD_TOO_LARGE` | Request body over 64 KiB |
| 429 | `RATE_LIMIT_ERROR` | Too many requests this minute; see below |
| 429 | `EVENT_CAP_EXCEEDED` | The project's monthly event cap is reached. Never retried; `retryAfter` is the time to the reset, or `nil` if the server did not say |
| none | `nil` | No response: network failure or timeout |
| 400 | `nil` | Refused by the SDK before sending — an event that breaks a rule, or a configuration error; `message` names it |
| 413 | `PAYLOAD_TOO_LARGE` | Refused by the SDK before sending: the request body would be over 64 KiB |

Cancelling the task that called `send` throws `CancellationError`, whatever
`throwOnError` says.

## Retries and rate limits

### The SDK sets `Idempotency-Key` for you

Every call generates an `Idempotency-Key` header, and reuses the **same** key on
the retry. The server deduplicates on it, so an event that timed out and got
retried is recorded once rather than twice.

You never set this header yourself. It is the main thing the SDK does for you
that raw HTTP does not — the endpoint *requires* the header (16–36 characters of
`[A-Za-z0-9_-]`) and rejects requests without one.

### What gets retried

| Response | Behaviour |
|---|---|
| 5xx, network failure, timeout | retried once after 1 second |
| 429 | retried once after the server's `Retry-After`, but only if that fits inside `maxRetryDelay` |
| 429 `EVENT_CAP_EXCEEDED` | never retried — only the next billing cycle clears it |
| Any other status, 3xx included | never retried — it will fail identically the second time |

The server rate-limits each API key in fixed one-minute windows, so `Retry-After`
can be as much as 60 seconds. Blocking your caller that long is rarely
acceptable, so beyond `maxRetryDelay` the client gives up immediately and puts
the remaining wait on `error.retryAfter`, letting you queue the event instead of
losing it.

## What the server adds

Every event comes back with more on it than you sent. LogDuck resolves the
request itself and stores the result as flat fields you cannot set — an event
can never claim an origin that is not its own:

| Field | |
|---|---|
| `requestip`, `requestagent` | The address and User-Agent the request came from. Not stored for a client key |
| `requestdevice`, `requestbrowser`, `requestuaversion` | Client keys only, in place of the two above: device class and browser family read from the User-Agent, and the version of the rules that read them |
| `sourcetype` | `client` or `server`, once the key has been marked as one |
| `requestcountry`, `requestcontinent` | ISO 3166-1 alpha-2, and one of `AF`/`AN`/`AS`/`EU`/`NA`/`OC`/`SA` |
| `requestregion` | First-level subdivision — state, province or region — by name |
| `requestcity`, `requestcityid` | City name, and its GeoNames id, which tells Portland, Oregon from Portland, Maine |
| `requestlat`, `requestlon` | The city's approximate centre, as decimal-degree strings |
| `requesttimezone` | IANA name, e.g. `Europe/Brussels` |

A country resolves for nearly every routable address; a city for rather fewer.
Region and city are independent, so an address can resolve to one without the
other — do not guard one on the other. The last four are present **only**
alongside a city, and absent rather than guessed: the database answers them for
a country-only lookup too, from the country's centroid, which for anywhere
larger than a small country is wrong for most of the people in it.

These locate a city, not a device — the underlying accuracy radius is typically
5–200 km. If you need finer, resolve it yourself and put it in the event's data.

## Site usage: screens and app lifecycle

`LogDuckUsage` counts how people move through your app — screen views, opens,
installs, time in the foreground — into the **Site** tab of your project. It is
not the events client: a hit never triggers a push or a webhook, and is billed
against its own allowance.

```swift
import LogDuck

let usage = LogDuckUsage(key: "ld_...")   // a client key, created once and kept

usage.screen("Checkout")
```

The key is a **client key** created in the dashboard with **allow requests
without an origin** switched on: an app sends no `Origin`, so without that
switch every hit is refused. A server key is refused too — the key ships inside
your app.

On iOS, iPadOS, Mac Catalyst, tvOS and visionOS the lifecycle is recorded for
you: `app.install` the first time the app ever runs, `app.open` once per launch,
and `app.background` / `app.foreground` as the app leaves and returns. On macOS,
watchOS and Linux call `open()`, `foreground()` and `background()` yourself.
`app.install` means the first time this SDK runs, so an update that adds it counts
your existing users too.

| Method | |
|---|---|
| `screen(_:previous:)` | A `screen.view`. `previous` defaults to the screen named by the last call |
| `dimensions:`, `setDimensions(_:)` | Up to ten lowercase keys describing the screen — `section`, `variant` — never an identifier (keys like `email` or `user_id` are refused) |
| `consent(true)` | The user agreed to be recognised across launches: a random install ID is minted, kept in `UserDefaults` and sent with every later hit. `consent(false)` deletes it. Stored by the server only once your organization has switched identity collection on in Settings and declared its basis; until then it is stripped and counted |
| `userId:` | Your own ID for the signed-in user, when you know it at launch. Links every hit to them, `app.open` included, and marks it logged in. Never written to the device |
| `identify(_:)` | The same for a sign-in that happens later |
| `clearIdentity()` | Forgets the user ID, at sign-out |
| `flush()`, `stop()` | Send now; stop recording and send what is queued |
| `await flushAndWait()` | Send now and wait for it, before a command-line program exits |

Each hit carries the screen, a random session ID (a new one after 30 minutes in
the background), your bundle identifier, the platform (`ios`, `ipados`, `macos`,
`tvos`, `watchos`, `visionos` or `linux`; Mac Catalyst and iOS apps on a Mac count
as `macos`), the app and OS versions and the SDK version. The server adds a country and a city from the address, and discards
the address.

Until `consent(true)`, nothing that identifies the device or the user is stored.
The SDK keeps one flag recording that the app has been installed, and unsent hits,
with their session ID, in the caches directory. The user ID is never written
there, so a hit sent by a later launch has none. A waiting hit keeps its install
ID; `consent(false)` strips it, though a request already in flight cannot be
recalled.

Hits are batched: sent a second after the first hit queues, at 50, and at once
when the app goes to the background — one request, inside a background task
where UIKit has one, with no timers running until it returns. The queue is
written to disk before the app is let go. An app launched into the background,
by a silent push or a background fetch, records no `app.open` and sends nothing
until it first becomes active, and `app.open` then starts a new session if 30
minutes have passed. A hit that waited more than 7 days is recorded with the time
it arrived.

A request holds at most 50 hits and 64 KiB. A hit that cannot be sent (offline,
a 5xx, a 429) stays queued, on disk, for the next flush, which waits out any
`Retry-After`; up to 500 are kept. A 413 splits the batch; a single hit too
large on its own is dropped with a warning. Any other status but a 5xx, a 3xx
included, drops the batch and warns once, so a wrong key is visible in your logs
rather than silently counted as nothing.

### Privacy manifest

The package ships `PrivacyInfo.xcprivacy`, which Xcode merges into your app's
privacy report. It declares `UserDefaults` access (reason `CA92.1`), the system
uptime that times a send (`35F9.1`), no tracking, and what `LogDuckUsage` collects for analytics: product interaction,
a user ID (`identify`), a device ID (the install ID, after `consent(true)`) and
coarse location (derived by the server from the address). Your App Store
privacy label must still cover what you send yourself, such as event `data`.

## Using the API without the SDK

The SDK is a convenience, not a requirement — `POST /v1/events` is a plain JSON
endpoint over HTTPS, usable from any language or from `curl`:

```bash
curl -X POST https://api.logduck.com/v1/events \
  -H "X-API-Key: ld_your_key_here" \
  -H "Idempotency-Key: $(uuidgen)" \
  -H "Content-Type: application/json" \
  -d '{"type":"order.placed","source":"ios-app","subject":"order_9127"}'
```

Full request and response reference:
**[logduck.com/docs#api-reference](https://logduck.com/docs#api-reference)**.

Going direct means you take on what the SDK handles: generating a valid
`Idempotency-Key` per event and reusing it across retries, honouring
`Retry-After` on a 429, and deciding which failures are worth retrying.

## Logging

Warnings go to `print` by default. Pass anything conforming to `LogDuckLogger`
to redirect them:

```swift
import OSLog
import LogDuck

struct OSLogLogger: LogDuckLogger {
    private let logger = Logger(subsystem: "com.example.app", category: "logduck")
    func warn(_ message: String) { logger.warning("\(message)") }
}

let logduck = LogDuckClient(
    apiKey: "ld_your_key_here",
    source: "ios-app",
    logger: OSLogLogger()
)
```

## Testing

`LogDuckTransport` is the injection point, so nothing has to touch the network:

```swift
import Foundation
import LogDuck

struct StubTransport: LogDuckTransport {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
        )!
        let body = Data(#"{"success":true,"eventId":"evt_1","time":"2026-01-01T00:00:00Z"}"#.utf8)
        return (body, response)
    }
}

let logduck = LogDuckClient(apiKey: "ld_test", source: "tests", transport: StubTransport())
```

## Development

```bash
swift build
swift test
swift build -Xswiftc -strict-concurrency=complete
```

SwiftPM has no registry — the git tag *is* the release. Bump
`logDuckSDKVersion` in `Sources/LogDuck/LogDuckClient.swift`, commit, then
`git tag vX.Y.Z && git push origin vX.Y.Z`. Because the tag is live the moment
it is pushed, `release.yml` runs the suite as a gate after the fact: if it
fails, delete the tag.

## License

MIT
