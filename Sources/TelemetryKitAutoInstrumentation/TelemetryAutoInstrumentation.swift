import Foundation
import os
import TelemetryKit

/// Opt-in automatic instrumentation for TelemetryKit: one call after `Telemetry.start`, then lifecycle, uncaught
/// exceptions and fatal signals, MetricKit exit reasons, screen views and taps are recorded without per-screen code.
///
/// Everything goes through the core, so the core's gates (build, consent, remote flag) and scrub apply, and nothing
/// here throws into the app. Names and attributes are constants or ids that pass `TapIds`; no label text, no stack
/// frames, no diagnostic JSON.
public enum TelemetryAutoInstrumentation {
    /// Which features to turn on (all default true) and their knobs
    public struct Options: Sendable {
        /// App became active / entered the background: `Telemetry.applicationDidBecomeActive()` / `applicationDidEnterBackground()`
        /// (do not also call them yourself)
        public var lifecycle = true
        /// `NSSetUncaughtExceptionHandler` and fatal signals, both chained to whatever was installed before
        public var uncaughtExceptions = true
        /// MetricKit crash/hang diagnostics as `app_exit` events and exit counts as `app_exit_counts` (iOS 14+)
        public var exitReasons = true
        /// `click` events from touches observed at `UIApplication.sendEvent`
        public var taps = true
        /// `view_changed` from `viewDidAppear` of the top view controller
        public var screenViews = true
        /// What is sent as a tap's `element_id`
        public var tapIds: TapIds = .automatic
        /// Where the fatal-signal marker is kept; nil = `Caches/telemetrykit/crash-marker`
        public var signalMarkerURL: URL?
        /// Wireframe session replay capture (requires `TelemetryReplay.configure(...)` and user opt-in)
        public var sessionReplay = false
        /// `device_button` events for the iPhone's volume buttons (seen through the volume they change) and `app_left` when the
        /// app leaves the screen; see `TelemetryDeviceButtons`
        public var buttons = true

        public init(lifecycle: Bool = true, uncaughtExceptions: Bool = true, exitReasons: Bool = true, taps: Bool = true, screenViews: Bool = true,
                    tapIds: TapIds = .automatic, signalMarkerURL: URL? = nil, sessionReplay: Bool = false, buttons: Bool = true) {
            self.lifecycle = lifecycle
            self.uncaughtExceptions = uncaughtExceptions
            self.exitReasons = exitReasons
            self.taps = taps
            self.screenViews = screenViews
            self.tapIds = tapIds
            self.signalMarkerURL = signalMarkerURL
            self.sessionReplay = sessionReplay
            self.buttons = buttons
        }
    }

    private static let installed = OSAllocatedUnfairLock(initialState: false)

    /// Turns the features on. Call once at launch, after `Telemetry.start` (a marker from a previous fatal signal is
    /// turned into an exception item here, which needs the client). Idempotent: later calls do nothing.
    @MainActor
    public static func install(_ options: Options = .init()) {
        let first = installed.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard first else { return }
        if options.uncaughtExceptions {
            UncaughtExceptions.install()
            CrashSignals.install(markerURL: options.signalMarkerURL ?? CrashSignals.defaultMarkerURL)
        }
        #if os(iOS) || os(watchOS)
        // Before the lifecycle, so that `app_left` is in the queue it writes and sends
        if options.buttons { DeviceButtonObserver.install() }
        #endif
        #if canImport(UIKit) && !os(watchOS)
        if options.lifecycle { Lifecycle.install() }
        if options.screenViews || options.sessionReplay {
            ViewObserver.install(recordScreenViews: options.screenViews, sessionReplay: options.sessionReplay)
        }
        if options.taps || options.sessionReplay {
            TapObserver.install(ids: options.tapIds, recordTaps: options.taps, sessionReplay: options.sessionReplay)
        }
        if options.sessionReplay { ReplayCaptureCoordinator.install() }
        #endif
        #if os(watchOS)
        if options.lifecycle { WatchLifecycle.install() }
        if options.sessionReplay { WatchReplay.install() }
        #endif
        #if os(iOS) && canImport(MetricKit)
        if options.exitReasons { MetricKitBridge.install() }
        #endif
    }
}
