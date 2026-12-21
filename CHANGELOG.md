# Changelog

All notable changes to this package are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package uses
[Semantic Versioning](https://semver.org/). SwiftPM has no registry: a version
is released by pushing its git tag.

## [1.1.0] - Unreleased

1.1.0 starts the version line LogDuck launches with. The earlier 2.x tags were pre-launch and are being archived; their history is kept below.

### Added
- `LogDuckError.code`: the server's `error.code` (`VALIDATION_ERROR`,
  `RATE_LIMIT_ERROR`, `EVENT_CAP_EXCEEDED`, `PAYLOAD_TOO_LARGE`, …).
- A privacy manifest (`PrivacyInfo.xcprivacy`): `UserDefaults` reason `CA92.1`,
  no tracking, and the data `LogDuckUsage` collects for analytics.
- visionOS is declared as a supported platform.

### Changed
- Error messages are the server's own when it sends one, with clearer defaults
  for 401, 403 and 413.
- A 429 with `EVENT_CAP_EXCEEDED` is never retried; `retryAfter` is the time to
  the monthly reset, or `nil` when the server does not say.
- Cancelling the task that called `send` now throws `CancellationError` and
  cancels the request, whatever `throwOnError` says.
- `timeout` now bounds the whole of each attempt, not just the gap between
  packets.
- `LogDuckUsage` sends its background flush inside a background task where UIKit
  has one, and waits out a 429's `Retry-After` before sending again.

### Fixed
- Length limits count UTF-16 code units, as the server does, so emoji no longer
  pass the client and fail on the server.
- `data` over 56 KiB as JSON is refused before sending.
- A repeated key in a `JSONValue` dictionary literal no longer crashes; the last
  value wins.
- `LogDuckUsage` caps each request at 64 KiB as well as 50 hits, and splits a
  batch the server refuses as too large (413) instead of dropping it. A 413 no
  longer logs that hits are not being recorded.

## [2.1.0] - 2026-10-26
### Added
- `LogDuckUsage`: screen views and app lifecycle for the Site tab.

## [2.0.0] - 2026-08-04
### Changed
- **Breaking:** flat CloudEvents wire names (`sessionid`); adds `message`.

## [1.0.0] - 2026-08-02
### Added
- First release: `LogDuckClient`, retries with a reused `Idempotency-Key`.

[Unreleased]: https://github.com/Log-Duck/logduck-swift/compare/v2.1.0...HEAD
[2.1.0]: https://github.com/Log-Duck/logduck-swift/compare/v2.0.0...v2.1.0
[2.0.0]: https://github.com/Log-Duck/logduck-swift/compare/v1.0.0...v2.0.0
[1.0.0]: https://github.com/Log-Duck/logduck-swift/releases/tag/v1.0.0
