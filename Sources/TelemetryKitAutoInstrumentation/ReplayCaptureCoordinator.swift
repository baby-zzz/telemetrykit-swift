#if canImport(UIKit)
import Foundation
import QuartzCore
import TelemetryKit
import UIKit

/// Coordinates event-driven, throttled wireframe capture with zero idle timers.
@MainActor
enum ReplayCaptureCoordinator {
    private static var enabled = false
    private static var throttler = ReplayCaptureThrottler()
    private static var scheduledTask: Task<Void, Never>?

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

    static func scheduleCapture() {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let action = throttler.requestCapture(now: now, interval: client.configuration.captureInterval)
        switch action {
        case .ignore:
            return
        case .nextTurn:
            scheduledTask = Task { @MainActor in
                await Task.yield()
                performCapture()
            }
        case .afterDelay(let delay):
            scheduledTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                performCapture()
            }
        }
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
        if let snapshot = WireframeCapture.capture(
            safeLabels: client.configuration.safeLabels,
            blockedIdentifiers: client.configuration.blockedIdentifiers
        ) {
            client.recordSnapshot(snapshot)
        }
    }
}
#endif
