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
    private static var movingTask: Task<Void, Never>?
    private static var captureCost: TimeInterval = 0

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

    static func handlePointers(_ events: [WireframePointerEvent], moving: Bool, finished: Bool) {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else { return }
        if !events.isEmpty { client.recordPointers(events) }
        if finished { scheduleCapture() } else if moving { scheduleMovingCapture(client.configuration) }
    }

    private static func scheduleMovingCapture(_ configuration: ReplayConfiguration) {
        guard movingTask == nil else { return }
        let delay = throttler.movingDelay(now: ProcessInfo.processInfo.systemUptime, interval: configuration.captureInterval, cost: captureCost)
        movingTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            movingTask = nil
            performCapture()
        }
    }

    /// Looks again while a spinner turns: nothing else says when it is gone and what was loaded
    private static func followSpinner(_ snapshot: WireframeSnapshot, _ configuration: ReplayConfiguration) {
        let spins = snapshot.contains { $0.icon == "spinner" }
        guard spins || sawSpinner else { return }
        sawSpinner = spins
        guard scheduledTask == nil else { return }
        scheduledTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0.2, configuration.captureInterval)))
            guard !Task.isCancelled else { return }
            scheduledTask = nil
            performCapture()
        }
    }

    private static var sawSpinner = false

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
            scheduledTask = nil
            performCapture()
        }
    }

    /// Captures the snapshot a change is waiting for right now (before the app goes to the background).
    static func capturePendingNow() {
        guard enabled, throttler.pending else { return }
        scheduledTask?.cancel()
        scheduledTask = nil
        performCapture()
    }

    static func reset() {
        scheduledTask?.cancel()
        scheduledTask = nil
        movingTask?.cancel()
        movingTask = nil
        sawSpinner = false
        throttler.cancelPending()
        enabled = false
        TelemetryReplay.setReadyObserver(nil)
    }

    private static func performCapture() {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else {
            throttler.cancelPending()
            return
        }
        throttler.didCapture(at: ProcessInfo.processInfo.systemUptime)
        let started = ProcessInfo.processInfo.systemUptime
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
            captureCost = ProcessInfo.processInfo.systemUptime - started
            client.recordSnapshot(snapshot)
            followSpinner(snapshot, client.configuration)
        }
    }
}
#endif
