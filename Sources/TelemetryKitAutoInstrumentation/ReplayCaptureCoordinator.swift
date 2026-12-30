#if canImport(UIKit)
import Foundation
import TelemetryKit
import UIKit

/// Coordinates event-driven, throttled wireframe capture with zero idle timers.
@MainActor
enum ReplayCaptureCoordinator {
    private static var enabled = false
    private static var throttler = ReplayCaptureThrottler()
    private static var scheduledTask: Task<Void, Never>?

    /// Whether a change is waiting for its snapshot, and when the last snapshot was captured (tests).
    static var capturePending: Bool { throttler.pending }
    static var lastCaptureTime: TimeInterval? { throttler.lastCaptureTime }

    static func install() {
        guard !enabled else { return }
        enabled = true
        TelemetryReplay.setReadyObserver {
            Task { @MainActor in
                ReplayCaptureCoordinator.scheduleCapture()
            }
        }
        scheduleCapture()
    }

    static func handleTouchEnded(at point: CGPoint) {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else { return }
        client.recordTouch(x: Double(point.x), y: Double(point.y))
        scheduleCapture()
    }

    static func handlePointers(_ events: [WireframePointerEvent], finished: Bool) {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else { return }
        if !events.isEmpty { client.recordPointers(events) }
        if finished { scheduleCapture() }
    }

    static func scheduleCapture() {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else { return }
        let configuration = client.configuration
        let delay = throttler.noteChange(now: ProcessInfo.processInfo.systemUptime, interval: configuration.captureInterval,
                                         settle: configuration.settleDelay, maxWait: configuration.maxSettleWait)
        scheduledTask?.cancel()
        scheduledTask = Task { @MainActor in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            performCapture()
        }
    }

    /// Captures the snapshot a change is waiting for right now (before the app goes to the background).
    static func capturePendingNow() {
        guard enabled, throttler.pending else { return }
        scheduledTask?.cancel()
        performCapture()
    }

    static func reset() {
        scheduledTask?.cancel()
        scheduledTask = nil
        throttler.cancelPending()
        enabled = false
        TelemetryReplay.setReadyObserver(nil)
    }

    private static func performCapture() {
        scheduledTask = nil
        guard enabled, let client = TelemetryReplay.client, client.canRecord else {
            throttler.cancelPending()
            return
        }
        throttler.didCapture(at: ProcessInfo.processInfo.systemUptime)
        #if os(watchOS)
        let captured = WatchReplay.snapshot(configuration: client.configuration)
        #else
        let captured = WireframeCapture.capture(
            safeLabels: client.configuration.safeLabels,
            blockedIdentifiers: client.configuration.blockedIdentifiers,
            unmaskedIdentifiers: client.configuration.unmaskedIdentifiers
        )
        #endif
        if let snapshot = captured {
            client.recordSnapshot(snapshot)
        }
    }
}
#endif
