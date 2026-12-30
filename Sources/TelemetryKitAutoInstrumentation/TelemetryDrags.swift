import CoreGraphics
import Foundation
import TelemetryKit

/// Drags the app reports itself, from a `DragGesture` it handles anyway: for watchOS, where touches cannot be observed. On
/// iOS this does nothing, as every touch is seen there. Scrolling and the system's own swipes on a watch stay unknown.
@MainActor
public enum TelemetryDrags {
    private static var paths = TouchPaths()
    private static var start: CGPoint?

    /// In `onChanged` of `DragGesture(coordinateSpace: .global)`: `value.startLocation` and `value.location`
    public static func changed(from start: CGPoint, to point: CGPoint) {
        #if os(watchOS)
        record(changedEvents(from: start, to: point, at: now))
        #endif
    }

    /// In `onEnded`, after which the finger is gone
    public static func ended(at point: CGPoint) {
        #if os(watchOS)
        record(endedEvents(at: point, time: now))
        ReplayCaptureCoordinator.scheduleCapture()
        #endif
    }

    /// A gesture the system took away has no end: the next one closes it
    static func changedEvents(from start: CGPoint, to point: CGPoint, at time: Int64) -> [WireframePointerEvent] {
        var events: [WireframePointerEvent] = []
        if self.start != start {
            self.start = start
            events += paths.began(id: 0, at: WireframeTouchPoint(timestampMs: time, x: start.x, y: start.y))
        }
        // The first report comes a few points in, at the same moment
        return events + paths.moved(id: 0, to: WireframeTouchPoint(timestampMs: time, x: point.x, y: point.y))
    }

    static func endedEvents(at point: CGPoint, time: Int64) -> [WireframePointerEvent] {
        start = nil
        return paths.ended(id: 0, at: WireframeTouchPoint(timestampMs: time, x: point.x, y: point.y))
    }

    #if os(watchOS)
    private static var now: Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }

    private static func record(_ events: [WireframePointerEvent]) {
        guard !events.isEmpty else { return }
        TelemetryReplay.client?.recordPointers(events)
    }
    #endif
}
