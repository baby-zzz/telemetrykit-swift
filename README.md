# TelemetryKit for Swift

[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fbaby-zzz%2Ftelemetrykit-swift%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/baby-zzz/telemetrykit-swift)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fbaby-zzz%2Ftelemetrykit-swift%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/baby-zzz/telemetrykit-swift)

A minimal Swift client for the [Grafana Faro](https://grafana.com/oss/faro/) receiver protocol: it posts events, logs,
exceptions and measurements as JSON to a Faro-compatible endpoint, such as the `faro.receiver` component of Grafana
Alloy. There is no OpenTelemetry and no third-party dependency. The core records only what your app calls; automatic
UI instrumentation is a separate, opt-in product (see "Automatic instrumentation").

Made by [Baby Zzz's](https://babyzzz.app/open-source), whose iOS app sends its diagnostics through it.

This is an independent project and is not affiliated with, endorsed by or sponsored by Grafana Labs. "Grafana" and
"Faro" are used only to describe the wire format and the receiver this library talks to.

- iOS 17+ and macOS 14+, Swift 6 (strict concurrency), Foundation only (UIKit for the background task on iOS).
- Two products: `TelemetryKit` (core) and the optional `TelemetryKitAutoInstrumentation`; see "Dependency footprint".
- Batching, retry with backoff and `Retry-After`, an offline file for what could not be sent, sessions, throttled events.
- Privacy by default: free strings are scrubbed before they are queued, a consent switch and a remote kill switch gate
  everything, and nothing is sent unless you configure an endpoint.

## Installation

Swift Package Manager, in `Package.swift`:

<!-- x-release-please-start-version -->
```swift
dependencies: [
    .package(url: "https://github.com/baby-zzz/telemetrykit-swift.git", from: "0.13.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "TelemetryKit", package: "telemetrykit-swift"),
        // optional, only when you want automatic instrumentation:
        .product(name: "TelemetryKitAutoInstrumentation", package: "telemetrykit-swift"),
    ]),
]
```
<!-- x-release-please-end -->

In Xcode: File > Add Package Dependencies, and enter the repository URL. (Replace the URL with where the package is hosted.)

### Using an unreleased build

To try changes in an app before they are tagged, use a local checkout instead of the GitHub URL:

- **Xcode:** drag the `telemetrykit-swift` folder into the project navigator (or File → Add Package Dependencies → Add
  Local…). A local package with the same name overrides the remote dependency until you remove it again.
- **Package.swift:** `.package(path: "../telemetrykit-swift")` in place of the `url:` dependency.

## Quick start

```swift
import TelemetryKit

// 1. Configure. Nothing is defaulted that identifies your app.
var configuration = TelemetryClient.Configuration(
    endpoint: URL(string: "https://collector.example.com/collect")!,
    app: FaroMeta.App(name: "my-app", namespace: "ios", version: "1.4.0+212", environment: "production",
                      bundleId: "com.example.myapp"),
    browser: .describing(name: "MyApp-iOS", version: "1.4.0", osName: "iOS", language: "en", mobile: true),
    eventDomain: "ios",                 // the `domain` of events
    consentKey: "telemetry_consent",    // UserDefaults keys
    debugOverrideKey: "MyTelemetry",
    sessionKey: "telemetry_session",
    release: !isDebugBuild              // your own flag: non-release builds send only when debugOverrideKey is true
)
configuration.sessionAttributes = ["platform": "ios"]   // becomes session_attr_platform in the receiver's output
configuration.consentDefault = true                      // default is false (opt-in)

// 2. Start once at launch (restores what the last run could not send).
Telemetry.start(configuration, storeURL: Telemetry.cachesFileURL("telemetry/pending.json"))

// 3. Open the remote gate when your server says so (nil = unknown yet: items wait in memory).
Telemetry.setRemoteEnabled(true)
Telemetry.setUser(accountID)            // an opaque id, nil after sign-out

// 4. Record.
Telemetry.event("stream_started", ["quality": "hd"])
Telemetry.eventThrottled("socket_disconnected", ["reason": "timeout"], interval: 60)
Telemetry.error(error, "alert")         // type, kind and scrubbed message; "alert" is where it happened
Telemetry.log(.warn, "keychain", "write failed")
Telemetry.measurement("socket_reconnect", ["reconnect_ms": 1840])

// 5. Lifecycle (e.g. from your scene delegate or ScenePhase handler).
Telemetry.applicationDidEnterBackground()   // flush within a UIKit background task, keep the rest in the file
Telemetry.applicationDidBecomeActive()   // also starts a session (session_start) when none is running
```

Names, categories and log messages are `StaticString`s on purpose: only constants say what happened; values are data and
get scrubbed. `TelemetryClient` can also be used directly (it is what the facade wraps), with an injected
`TelemetryTransport`, `UserDefaults`, clock and offline file, which is how the tests drive it.

### Gates

| Gate | Set by | Effect |
|---|---|---|
| Build | `Configuration.release`, `debugOverrideKey` in `UserDefaults` | A non-release build does not start the client unless the override is true |
| Consent | `Telemetry.setConsent(_:)`, stored under `consentKey` | Off drops everything queued and stored, and records nothing |
| Remote flag | `Telemetry.setRemoteEnabled(_:)` | `nil` = unknown: record in memory only. `false`: drop everything. `true`: send |

### User

`Telemetry.setUser(_:)` takes an opaque id after a sign-in or a restored session, and `nil` after a sign-out. Items carry
the user (Faro `meta.user.id`, Loki `user_id`) from the moment they are recorded. A new id (none before, or a different
one) records one `user_identified` event in `eventDomain`, carrying that user, so a session whose `session_start` was
recorded before the sign-in still names its user even when nothing else is recorded afterwards. It is recorded like any
other item: nothing without consent or with the remote flag off, held in memory while the flag is unknown, and it counts
as activity, so with no session running it starts one (`session_start`, then `user_identified`, both with the user). The
same id again, or `nil`, records nothing.

### Configuration

All of the tunables have defaults; the identifying fields (endpoint, app, browser, event domain, the three keys, `release`)
are required and have none. See `TelemetryClient.Configuration` for the full list: `sdk` (defaults to this library),
`sessionAttributes`, `consentDefault`, `errorKind`, `maxErrorValueLength` (500), `flushDelay` (5 s), `maxBatch` (50),
`maxPending` (500), `maxStoredBytes` (512 KiB), `maxStoredAge` (24 h), `backoff` ([5, 30, 120, 600] s),
`sessionInactivityTimeout` (15 min, no maximum length), `extraSecretParameters`, `extraScrubPatterns`, `scrubPolicy`.

`errorKind` turns an `Error` into a stable, low-cardinality string that is put in front of its message. The default is
`domain#code`. Replace it if your errors carry a better kind; it must not include user info.

## Automatic instrumentation (optional companion)

`TelemetryKitAutoInstrumentation` is a separate product for apps that want lifecycle, crashes, exit reasons, screen views
and taps without per-screen code. An app that does not add it gets none of it. Same feature set and event shapes as the
Android companion (`telemetrykit-androidx`).

```swift
import TelemetryKit
import TelemetryKitAutoInstrumentation

Telemetry.start(configuration, storeURL: Telemetry.cachesFileURL("telemetry/pending.json"))
TelemetryAutoInstrumentation.install()   // one call, after Telemetry.start; idempotent
```

Each feature is a `Bool` in `TelemetryAutoInstrumentation.Options`, all `true` by default:
`install(.init(lifecycle: true, uncaughtExceptions: true, exitReasons: true, taps: true, screenViews: true, tapIds: .automatic))`.
Everything goes through the core, so the build, consent and remote gates and the scrub apply; no call throws into the app.

| Option | What it does |
|---|---|
| `lifecycle` | `didBecomeActive` / `didEnterBackground` call `Telemetry.applicationDidBecomeActive()` / `applicationDidEnterBackground()` (session start, flush and persist). Do not also call them yourself. |
| `uncaughtExceptions` | `NSSetUncaughtExceptionHandler` and fatal signals, chained (below) |
| `exitReasons` | MetricKit (iOS 14+): `MXCrashDiagnostic` / `MXHangDiagnostic` / CPU and disk-write exceptions become event `app_exit` with `reason` (`crash`, `hang`, `cpu_exception`, `disk_write_exception`) plus `exception_type` (`EXC_BAD_ACCESS`...) and `signal` (`SIGSEGV`...) when MetricKit gives them; `MXAppExitMetric` counts become one measurement `app_exit_counts` (`fg_normal`, `bg_memory_pressure`...; zeros left out). Never call stacks or the diagnostic JSON. Deduplicated per payload time range (kept in `UserDefaults`), as MetricKit redelivers past payloads. |
| `screenViews` | `view_changed` and `meta.view.name` from `viewDidAppear` of the appearing view controller (a one-time, safe method exchange that always calls the original) |
| `taps` | `click` events from touches seen at `UIApplication.sendEvent` (observed only, never consumed or altered) |
| `buttons` | `device_button` for the iPhone's volume buttons, seen through the volume they change: `button` (`volume_up`/`volume_down`) and `action` (`volume_changed`, then `volume_changing` while a button is held). Control Center can change the volume too, a press at full or zero volume changes nothing, and iOS reports the volume only while an audio session is active (the app's session is only read). `app_left` when the app leaves the screen (iOS, watchOS): apps are not told about the side button, the Action button or a press of the crown. A watch view that handles the crown itself calls `TelemetryDeviceButtons.crownTurned(by:)` for `turn` events. The replay player shows them on the drawn device |

### Uncaught exceptions and fatal signals

- **Exceptions.** The handler records an exception item (`type` = the exception name, `value` = the core's error value with the
  reason, scrubbed; no stack frames; context `where` = `uncaught`, `thread` = `main`/`background`, `fatal` = `true`), writes
  the queue to the core's pending file synchronously with `TelemetryClient.persist()` (no network on the crashing thread; it
  is sent on the next launch, so give `Telemetry.start` a `storeURL`), then calls the previous handler, always, even if
  recording failed.
- **Signals.** Swift runtime crashes (a failed force unwrap, an array index out of range) arrive as `SIGTRAP`/`SIGILL`.
  `SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP` and `SIGFPE` are caught with `sigaction`: the handler only does
  async-signal-safe work, `write(2)` of a pre-built record (`TKM1 <signal>`) to a file descriptor opened at install
  (`Caches/telemetrykit/crash-marker`, or `Options.signalMarkerURL`), then restores the previous handler and re-raises the
  signal. A recursion guard covers a fault inside the handler, and a crash the exception handler already recorded writes no
  marker. At the next launch `install` turns the marker into one exception item (`type` = the signal name, `where` =
  `uncaught`, `fatal` = `true`) and deletes it; without a started client the marker waits. An alternate signal stack is
  set on the installing thread when it has none, so stack overflows are seen.
- **Coexistence with Crashlytics and other reporters.** Nothing is replaced: the exception handler and every signal
  disposition that was installed before is called afterwards. Honest caveats: (1) the last installer is called first. If
  a reporter installs *after* `install()` and does not chain, our marker is not written (the next launch's MetricKit
  `app_exit` still counts the crash); install after your other reporters to see crashes first. (2) Reporters that catch
  crashes as Mach exceptions (Crashlytics, PLCrashReporter) see a crash before any signal handler runs, and the process
  may end without a signal reaching us; MetricKit's `app_exit` is then the signal that counts it. (3) Only one handler
  per signal is active; a reporter that installs its own without saving the previous one cuts the chain, whatever the order.
- Crashes and `app_exit` are independent signals of the same crash; count one of them, or both with that in mind.

### Screen views

`view_changed` from the appearing view controller's type name (`SettingsViewController`). Skipped: containers
(`UINavigationController`, `UITabBarController`, `UISplitViewController`, `UIPageViewController`, alert and input
controllers), controllers embedded in a non-container parent, system classes, and anything with a generic or private name.
A `UIHostingController<ContentView>` is named `ContentView`; `UIHostingController<AnyView>` is skipped.

SwiftUI apps call `TelemetryViews.changed("monitor")` for finer names (a constant from your own list, never data).
**Precedence:** once your app has called `changed(_:)`, the automatic names stop; repeated calls with the same name record
one event.

### Gestures in a replay

With session replay on, every finger's way is recorded on iOS: swipes, drags, scrolls, long presses and gestures with several
fingers (positions and times only, thinned out). Touches on the keyboard are left out, and a finger that comes down on a text
field is not followed.

### Taps

No per-button code: the observer recognises a tap (one finger, began to ended, under 10 pt movement, under 0.5 s),
hit-tests the view under it and sends `click` with:

- `element_id`: the nearest `accessibilityIdentifier` on the hit view or its ancestors, through the id policy below ("" when
  there is none, so gaps show up);
- `element_tag`: `button`, `switch`, `cell`, `control` or `view` (nearest such view above the hit view; `view` when only an id was found);
- `element_class`: the window kind, `main`, `sheet` (inside a presented controller) or `alert` (alert controller, or a window above the normal level).

A tap with neither an id nor an interactive ancestor records nothing. **Never label text.**

**SwiftUI.** SwiftUI's `accessibilityIdentifier` lives in its lazily built accessibility tree, not on a `UIView`, so the
hit test cannot rely on it. The explicit path is `.telemetryTap("monitor-tile", element: .button)` (a non-interactive
background view that is asked first; `id` is a `StaticString`, so a constant). UIKit views need nothing beyond their
`accessibilityIdentifier`.

`TapIds` decides what is sent as `element_id`:

- `.automatic` (default): sent when it matches `^[A-Za-z][A-Za-z0-9_.:-]{0,63}$`, has no run of four or more digits, no `@`,
  and passes the core scrub unchanged; otherwise `[masked]`.
- `.allowList(literals: ["sign-in-button"], templates: ["monitor-tile-*"])`: a literal is sent as is, an id matching a
  template (`*` = any text) as the template, everything else `[masked]`. Recommended when identifiers can embed user data.

`.automatic` also masks an id with a generated-looking segment (six or more letters and digits mixed, or eight or more hex
characters with a digit: UUIDs, hashes). It cannot tell `alert-cry-Nursery` from a constant, so an app whose identifiers are
built from names must use `.allowList` with templates.

### Privacy rules of the companion

Names and attribute values are constants, enumerations or ids that passed `TapIds`; free strings (exception reasons) go
through the core's scrub. No stack frames, no diagnostic JSON, no label text, no URLs. Consent off, the remote flag off or a
non-release build drop everything, exactly as for the core.

### Dependency footprint

| Product | Depends on | Platforms |
|---|---|---|
| `TelemetryKit` (core) | Foundation (and UIKit behind `#if canImport(UIKit)`, only for the background task) | iOS 17+, macOS 14+ |
| `TelemetryKitAutoInstrumentation` | `TelemetryKit`, Foundation, UIKit, MetricKit (iOS only), SwiftUI (only for `.telemetryTap`). No third-party code. | iOS 17+; on macOS only the exception and signal handlers build, the UIKit features are compiled out |

The core never imports SwiftUI, MetricKit or the companion (a test checks that).

## Session replay identifiers

Apps build identifiers from data (`alert-cry-Nursery`, `monitor-camera-<uuid>`), so an identifier is **never recorded as it
is** unless the app said it is a constant. `ReplayConfiguration.replayIds` is an `ElementIds` (the rule of `TapIds`, which
is now a typealias of it, in the core; code importing either product keeps compiling):

- `.none` (default): every identifier is recorded as `data-tk-id="[masked]"`, with no `title` tooltip.
- `.allowList(literals: ["sign-in-button"], templates: ["alert-cry-*", "monitor-camera-*"])`: a literal is recorded as it
  is, an id matching a template as the template (`alert-cry-Nursery` becomes `alert-cry-*`), every other id is `[masked]`.
  Pass your constant ids, including every id the replay player's brand assets match, and a template for each family built
  from data.
- `.automatic`: ids that look like constants are recorded. **Not safe for replay.** It masks spaces, long digit runs, UUIDs,
  hashes, `@` and scrubbed text, but it cannot tell a one-word name like `Nursery` from a constant, so
  `alert-cry-Nursery` passes. Use it only when no identifier of the app is built from data.

```swift
ReplayConfiguration(ingestURL: url, accessTokenProvider: { token },
                    replayIds: .allowList(literals: ["sign-in-button"], templates: ["alert-cry-*", "monitor-camera-*"]))
// reuse the taps' policy: replayIds: tapIds (TapIds is ElementIds)
```

### Unmasking text of fixed fields

Some text is not a dictionary string yet can never be user data, such as the Language page's rows showing each language's own
name (`Deutsch`). Instead of listing every such string in `safeLabels`, list the fields:
`ReplayConfiguration.unmaskedIdentifiers` is an `ElementIds` (same type and matching as `replayIds`; `.none` by default):

```swift
ReplayConfiguration(ingestURL: url, accessTokenProvider: { token },
                    unmaskedIdentifiers: .allowList(literals: ["plan-name"], templates: ["language-*"]))
// Text(language.nativeName).accessibilityIdentifier("language-de")
// or HStack { Text(...) }.telemetryReplay(.radio, id: "language-de", checked: isSelected)
```

The text of an element whose accessibility identifier (or `telemetryReplay` id) matches, and of its descendants, is recorded
as written. List only fields whose text can never be user data. Rules: `blockedIdentifiers` and `blocked: true` markers always
win, text input (`UITextField`, `UITextView`, secure and search fields, SwiftUI `TextField`, `SecureField`, `TextEditor`) is
never unmasked whatever its id, and `.automatic` and `.none` list nothing. A SwiftUI `Text` is read from accessibility, so
put the identifier on the `Text` or on a container that has a `telemetryReplay` marker with that id.

The screen name in the `Meta` event must look like a constant too, else it is `app://main`. Free text never reaches a
recording: labels and values stay masked unless listed in `safeLabels`, icon keys come from a closed list or are stated by
the app.

## Session replay fidelity

- **Icons.** Symbol (`UIImage(systemName:)`) and template images up to 96 pt are drawn as icons, not blocked images; photos,
  video and web views stay blocked. The icon key is inferred from the identifier or accessibility label (closed list; a verb
  such as "add" wins over the noun after it, `play` gives none). State it where inference is wrong or missing:
  `view.telemetryReplayIcon("add")` (UIKit) or `.telemetryReplay(.icon, icon: "add")` (SwiftUI); a lowercase constant, never data.
- **Buttons.** A `UIButton.Configuration` button without its own background colour but with a light title (a filled button)
  gets its tint as background.
- **Toggles.** `UISwitch`, accessibility elements with the toggle trait and a value of `1`/`on`/`true` (read as yes or no
  only) are captured as checked (`tk-checked`); a selected toggle, checkbox or radio element is checked too.

## Apple Watch

The packages also build for watchOS 10 and later. watchOS gives an app no view tree to read, so a replay there shows only
the SwiftUI views you declare; a view without a marker is never recorded. Give each one its id, its text and how to draw it:

```swift
Button { TelemetryTaps.record("start"); start() } label: { Text(title) }
    .telemetryReplay(.button, id: "start", text: title,
                     style: WireframeStyle(backgroundColor: "#0a84ff", cornerRadius: 22, textColor: "#ffffff"))
```

- **Covers.** Put `.telemetryReplayOccludes(.black)` on every screen, pushed page, sheet and full-screen cover: while it is open
  the replay shows only what is declared inside it. Without it, the views of the screen beneath show through.
- **Text** is masked by the same rules as elsewhere: shown only when it is listed in `safeLabels`.
- **Bars.** A title or a button that stays while the page scrolls beneath it takes `above: true`: the replay then draws it over
  views that appeared later.
- **Shrunk views.** watchOS draws rows at the screen's edge and pages that open smaller; the text size, corners and border of
  the `style` shrink with the view, so give them as laid out.
- **Taps** are recorded where the app calls `TelemetryTaps.record(_:)`; no gesture is added to the view.
- **Drags** are recorded from a `DragGesture(coordinateSpace: .global)` the app handles anyway: `TelemetryDrags.changed(from: value.startLocation, to: value.location)`
  in `onChanged`, `TelemetryDrags.ended(at: value.location)` in `onEnded`. Scrolling and the system's own swipes cannot be seen.
- **Screens** are named with `TelemetryViews.changed(_:)`.
- **Device.** The session says `formFactor: "watch"` and `screenShape: "square"`, so the player draws a watch.

A watch app without a token of its own can pass a `ReplayTransport` that asks the paired iPhone for the `session` request
and uploads the chunks itself.

## Session replay theme

Each wireframe snapshot tells the replay player whether the app was in light or dark theme (`data-tk-theme` on the
replay's `<body>`, which also switches the neutral canvas colour). `ReplayConfiguration` picks the theme per snapshot:

1. `themeProvider` (`@Sendable () -> ReplayTheme?`), to map the app's own light/dark theme directly; a nil result falls through.
2. `defaultTheme`: `.light` or `.dark` forces that theme; `.system` (the default) continues.
3. The theme the companion detected from the captured window (the root view controller's `userInterfaceStyle`, so a SwiftUI
   `.preferredColorScheme` override counts, else the window's); unknown when the style is `.unspecified`.
4. Light.

```swift
ReplayConfiguration(ingestURL: url, accessTokenProvider: { token },
                    defaultTheme: .system,
                    themeProvider: { AppTheme.current.isDark ? .dark : .light })
```

## Session replay capture timing

A snapshot is captured once the UI has settled, so a screen transition or crossfade is never recorded half-way (alpha is
not part of the wireframe, so both screens would show at full strength). Every change (a view change, a touch, a screen
change) restarts a wait of `settleDelay` (default 0.25 s); when changes never stop, a snapshot is captured `maxSettleWait`
(default 1 s) after the first unsettled change. `captureInterval` still keeps two snapshots apart. Touches are recorded
immediately, only the snapshot that follows them waits. A pending snapshot is captured right away when the app enters the
background.

```swift
ReplayConfiguration(ingestURL: url, accessTokenProvider: { token }, settleDelay: 0.25, maxSettleWait: 1.0)
```

## Session replay stacking and occluding layers

Wireframe nodes are stacked in draw order: a view drawn later (a later subview, or a higher `zPosition`) is above an earlier
one, and SwiftUI markers follow their position in the view hierarchy rather than the order they appeared in. A full-screen
overlay therefore hides the page beneath it in the replay when the overlay draws an opaque background UIKit can read. For an
overlay that UIKit cannot read (a SwiftUI shield, a privacy screen drawn by a layer), declare it an opaque layer. The replay
then draws its bounds in that colour (always fully opaque, inline, so the player's stylesheet cannot make it transparent),
above everything drawn before it and below its own content:

```swift
// SwiftUI
ZStack { ShieldContent() }
    .telemetryReplayOccludes(Color(red: 0.18, green: 0.02, blue: 0.24))

// UIKit
shieldView.telemetryReplayOccludes(UIColor(red: 0.18, green: 0.02, blue: 0.24, alpha: 1))
```

Declare it on the overlay's root view, so the colour sits directly beneath the overlay's content. Pass nil in UIKit to remove it.

## Privacy notes

- **Scrubbing.** Every free string (event attributes, log context, exception values and context, measurement context) is
  scrubbed before it is queued: values of secret query parameters (`token`, `access_token`, `refresh_token`, `id_token`,
  `code`, `state`, `session_state`, `key`, `password`, `secret`, `signed`, `ts`), e-mail addresses (letters-only top-level
  domain, so `sdk@1.2.3` stays), `Bearer` tokens, and `scheme://user:pass@host` credentials. Add your own with
  `extraSecretParameters` (literal names) and `extraScrubPatterns` (regular expressions, every match becomes
  `[REDACTED]`). The scrub fails closed: if a pattern does not compile, every string is replaced by `[REDACTED]`. It is a
  safety net, not a licence to put personal data in attributes. Error messages are sent (scrubbed); if yours can contain
  personal data, set `errorKind` and consider your own wrapper.
- **Configurable scrubbing.** The default is everything scrubbed. `Configuration.scrubPolicy` (a `ScrubPolicy`) switches
  fields off one by one: `eventAttributes`, `logMessages`, `logContext`, `exceptionValues`, `exceptionContext`,
  `measurementContext` (all true by default). The presets are `.all` (the default) and `.none`. Every recording function
  (`event`, `eventThrottled`, `error`, `log`, `measurement`, and `TelemetryClient.record`) takes a last, optional
  `scrub: Bool?`: `nil` follows the policy, `true` scrubs every free string of that item, `false` none of them. Names,
  types, levels, `where`, timestamps and meta are not free text and are never scrubbed. When scrubbing runs it still fails
  closed. Whatever you turn off is sent as is: keeping personal data and credentials out of it is then your app's
  responsibility.

  ```swift
  var configuration = TelemetryClient.Configuration(/* ... */)
  configuration.scrubPolicy = ScrubPolicy(eventAttributes: true, exceptionValues: false)  // raw error messages only
  // configuration.scrubPolicy = .none                                                    // nothing scrubbed

  Telemetry.event("link_opened", ["url": url], scrub: true)   // always scrubbed, whatever the policy
  Telemetry.error(error, "import", scrub: false)              // never scrubbed, whatever the policy
  ```
- **Consent.** Honour the user's choice: `consentDefault` is false, so a host that wants opt-out sets it to true
  deliberately. Turning consent off deletes the queue and the offline file.
- **User id.** Use an opaque, stable identifier (such as an identity provider's subject or a random UUID), never an e-mail
  address, phone number or name. Pass `nil` on sign-out. The id is sent in `meta.user.id` with every payload.
- **Offline file.** Unsent items are kept in a small JSON file (size and age capped, deleted on consent off or when the
  remote flag turns off). On iOS it is written with file protection `completeUntilFirstUserAuthentication`.
- Keep a second scrub on the server side (see below); the client's scrub is the first layer.

## Alloy `faro.receiver` example

```alloy
faro.receiver "default" {
  server {
    listen_address           = "127.0.0.1"
    listen_port              = 12347
    // Native clients send no Origin header; browsers need their origins listed
    cors_allowed_origins     = []
    max_allowed_payload_size = "1MiB"
  }

  output {
    logs   = [loki.process.faro_scrub.receiver]
    traces = [otelcol.exporter.otlp.tempo.input]
  }
}

loki.process "faro_scrub" {
  // A second scrub on the server, e.g. e-mail addresses
  stage.replace {
    expression = "[\\w.%+-]+@[a-z0-9.-]+\\.[a-z]{2,}"
    replace    = "[email]"
  }
  forward_to = [loki.write.default.receiver]
}
```

Put an authenticating or rate-limiting reverse proxy in front of the listener if it is reachable from the internet. The
receiver turns `meta` into logfmt keys on each Loki line (`app_name`, `app_namespace`, `session_id`,
`session_attr_<key>`, `user_id`, `browser_os`, `view_name`, ...), so these are the fields to filter dashboards on.

## Wire format

`POST <endpoint>`, `Content-Type: application/json`:

```json
{
  "meta": {
    "app": { "name": "my-app", "namespace": "ios", "version": "1.4.0+212", "environment": "production", "bundleId": "com.example.myapp" },
    "sdk": { "name": "telemetrykit-swift", "version": "0.1.0" },
    "session": { "id": "k3fA9xQ2pL", "attributes": { "platform": "ios" } },
    "user": { "id": "opaque-id" },
    "view": { "name": "settings" },
    "browser": { "name": "MyApp-iOS", "version": "1.4.0", "os": "iOS 26.1", "mobile": true, "language": "en" }
  },
  "events": [{ "name": "session_start", "domain": "ios", "timestamp": "2026-11-09T04:53:20.250Z" }],
  "logs": [], "exceptions": [], "measurements": []
}
```

Empty arrays are omitted. Consecutive items with the same meta go in one request; a sign-in or a new session starts a new
one. 2xx is success; 408, 429 and 5xx are retried with backoff (and `Retry-After`); other statuses drop the batch.

## Development

```sh
swift build
swift test --no-parallel   # runs on macOS, no simulator needed; serialized: the test targets share the global Telemetry client
swiftlint           # optional, rules in .swiftlint.yml
```

## License

ISC License, copyright 2026 Baby Zzz's LLC. See [LICENSE](LICENSE).
