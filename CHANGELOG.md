# Changelog

All notable changes to this package are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package uses
[Semantic Versioning](https://semver.org/). SwiftPM has no registry: a version
is released by pushing its git tag.

## [0.1.0] - 2026-12-23

The first beta. Until 1.1.0, a new minor version may contain breaking changes; this file lists them. The higher-numbered versions below came before it. They were pre-launch, and their tags are being archived.

### Added
- `userId` on an event: the end user who acted, with the client's `userId` as the default for events that set none.
- `LogDuckUsage`: a `userId` parameter, so `app.open` is linked to the user too, and `clearIdentity()` for sign-out.
- Where the end user is: `userIp`, `userCountry`, `userRegion`, `userCity`, `userLatitude` and `userLongitude`.
- `LogDuckError.code`: the server's `error.code` (`VALIDATION_ERROR`,
  `RATE_LIMIT_ERROR`, `EVENT_CAP_EXCEEDED`, `PAYLOAD_TOO_LARGE`, …).
- A privacy manifest (`PrivacyInfo.xcprivacy`): `UserDefaults` reason `CA92.1`,
  no tracking, and the data `LogDuckUsage` collects for analytics.
- visionOS is declared as a supported platform.

### Changed
- `LogDuckUsage` reports the platform it runs on: `ios`, `ipados`, `macos`, `tvos`, `watchos`,
  `visionos` or `linux`. Every hit said `ios` before.
- An event type the server would refuse, such as `order-placed`, is refused before it is sent.
- Error messages are the server's own when it sends one, with clearer defaults
  for 401, 403 and 413.
- A 429 with `EVENT_CAP_EXCEEDED` is never retried; `retryAfter` is the time to
  the monthly reset, or `nil` when the server does not say.
- Cancelling the task that called `send` now throws `CancellationError` and
  cancels the request, whatever `throwOnError` says.
- `timeout` now bounds the whole of each attempt, not just the gap between
  packets, for a transport passed to the client too.
- A send never blocks longer than `timeout + maxRetryDelay` (40 s by default),
  retry included, as in the .NET client: the retry gets what is left of that
  budget and is not made when its wait would not fit.
- Surrounding whitespace in `apiKey` is trimmed. An empty key, one with a
  control character, or a `baseURL` that is not https (http only for
  localhost) is a configuration error: `send` fails locally without a request.
- A redirect is neither followed nor retried, so the API key is never passed on
  to another address.
- `LogDuckResponse.ignoredFields` lists fields the server did not recognise;
  the client warns the first time it sees any.
- `LogDuckUsage` sends its background flush inside a background task where UIKit
  has one, begun before the `didEnterBackground` handler returns, and waits out
  a 429's `Retry-After` before sending again.
- `LogDuckUsage` launched into the background (silent push, background fetch)
  records `app.open` only when the app first becomes active, in a new session.

### Fixed
- Length limits count UTF-16 code units, as the server does, so emoji no longer
  pass the client and fail on the server.
- `data` over 56 KiB as JSON is refused before sending.
- A repeated key in a `JSONValue` dictionary literal no longer crashes; the last
  value wins.
- `LogDuckUsage` caps each request at 64 KiB as well as 50 hits, and splits a
  batch the server refuses as too large (413) instead of dropping it. A 413 no
  longer logs that hits are not being recorded.
- `background()` writes the queue to disk before it returns, rather than after
  any flush already in flight.
- An absurdly large `Retry-After` no longer crashes the app; it is read as a year.
- An event whose whole body would pass 64 KiB is refused before sending, with
  `PAYLOAD_TOO_LARGE`.
- `LogDuckUsage` clips the app and OS versions to the server's 64 characters,
  where an overlong one made every hit invalid.

## 2.1.0 - 2026-10-26
### Added
- `LogDuckUsage`: screen views and app lifecycle for the Site tab.

## 2.0.0 - 2026-08-04
### Changed
- **Breaking:** flat CloudEvents wire names (`sessionid`); adds `message`.

## 1.0.0 - 2026-08-02
### Added
- First release: `LogDuckClient`, retries with a reused `Idempotency-Key`.

[0.1.0]: https://github.com/Log-Duck/logduck-swift/releases/tag/v0.1.0
