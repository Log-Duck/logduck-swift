# Changelog

All notable changes to this package are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package uses
[Semantic Versioning](https://semver.org/). SwiftPM has no registry: a version
is released by pushing its git tag.

## [0.1.0] - 2026-12-23

The first beta. Until 1.1.0, a new minor version may contain breaking changes; this file lists them. Higher-numbered tags were pre-launch builds and are being archived; nothing in this version is kept for them.

### Added

- `LogDuckClient`: sends an event to LogDuck. One retry on a 5xx, a network failure or a short rate limit, under one `Idempotency-Key`. Cancelling the task cancels the send.
- Errors are logged and `send` returns `nil`, or `LogDuckError` is thrown with `throwOnError`. It carries the server's status, `code` and message, and `retryAfter` on a 429.
- `userId` on an event, with a default on the client, and where the user is: `userIp`, or `userCountry`, `userRegion` and `userCity`, or `userLatitude` and `userLongitude`.
- `LogDuckUsage`: screen views and the app lifecycle for the Site tab, with the platform each came from. Unsent hits wait on disk, without the user ID. Nothing identifying is stored before `consent(true)`. The `userId` parameter, `identify()` and `clearIdentity()` link hits to a signed-in user.
- Checks the event against the server's rules before sending it: field lengths, the type's characters, 56 KiB of `data` and 64 KiB in all.
- A send never blocks longer than `timeout + maxRetryDelay`, retry included (40 seconds by default).
- The API key is sent over https only (http for localhost), never to a redirect's target, and never written to a log.
- A privacy manifest.
- iOS 13, macOS 10.15, tvOS 13, watchOS 6, visionOS 1 and Linux.

[0.1.0]: https://github.com/Log-Duck/logduck-swift/releases/tag/v0.1.0
