# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project uses [Semantic Versioning](https://semver.org/).

## [0.13.0] - 2026-12-31

### Added
- marked views that stay above what appears later
- the session request says which library version records

### Fixed
- texts and corners shrink with their view, a logo inside a spinner is kept

## [0.12.1] - 2026-12-31

### Fixed
- pull to refresh is recorded while it is pulled, with its spinner and what it loaded

## [0.12.0] - 2026-12-30

### Added
- swipes, drags, pinches and holds in session replays

## [0.11.0] - 2026-12-30

### Added
- the iPhone's volume buttons, crown turns and app_left

### Fixed
- an open watch screen hides the views of the screens beneath it
- a watch screen with pushed pages no longer makes SwiftUI update without end

## [0.10.0] - 2026-12-30

### Added
- watchOS support with declared marks, taps and a watch form factor

## [0.9.0] - 2026-12-18

### Added
- unmaskedIdentifiers allow-list for text of fixed fields

## [0.8.0] - 2026-12-17

### Added
- checked state for marked checkbox and radio rows; spinners

## [0.7.0] - 2026-12-17

### Changed
- element ids are masked unless the app allow-lists them (breaking)

### Added
- toggle state, explicit and better inferred icons, symbol images as icons

## [0.6.0] - 2026-12-15

### Added
- record the app's light or dark theme in every wireframe snapshot
- follow draw order and capture occluding layers in wireframes
- capture snapshots once the UI settles

## [0.5.0] - 2026-12-13

### Added
- opt-in TelemetryKitAutoInstrumentation product with automatic instrumentation
- add generic wireframe session replay with rrweb v2 encoding

## [0.4.0] - 2026-11-13

### Added
- a new user records user_identified, so a session names its signed-in user

## [0.3.0] - 2026-11-09

### Added
- a session starts when the app becomes active, not only with the first recorded item

## [0.2.0] - 2026-11-09

### Added
- configurable scrubbing (policy per field, presets, per-call override)

### Fixed
- never scrub the library's own category key
- exempt where and category only in the maps the library fills
- the library's log category wins over a caller's category key

## [0.1.0] - 2026-11-09

First release, extracted from the Baby Zzz iOS app.

### Added
- `TelemetryClient`: a queue that batches items (by size and delay), groups them by meta, retries failures with backoff
  and `Retry-After`, keeps unsent items in an offline file, and joins concurrent flushes into one drain.
- `Telemetry` facade for events, throttled events, handled errors, warn/error logs and measurements, with the
  release/debug "build allows" gate, the user's consent and a tri-state remote flag (unknown holds in memory, disabled
  drops, enabled sends).
- `TelemetryScrub`: secret query parameters, e-mail addresses, bearer tokens and `scheme://user:pass@` credentials, failing
  closed; extra parameter names and regular expressions through the configuration.
- `TelemetrySession`: a session that lasts until a configurable inactivity timeout, with no maximum length.
- `TelemetryTransport` protocol and `URLSessionTelemetryTransport` (ephemeral session).
- Faro payload types (`FaroPayload`, `FaroMeta`, events, logs, exceptions, measurements).
- A UIKit background task for flushing when the app leaves the foreground (iOS only).
- Platforms: iOS 17, macOS 14; Swift 6 language mode.
