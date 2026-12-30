import Foundation
import TelemetryKit

/// Turns the phases of touches into what a replay shows of them: each finger's start, its path and its end. A path begins
/// once the finger left the tap's tolerance, is thinned out and goes out in pieces, so a long drag is not lost when the app
/// ends. Pure (no UIKit), so it is tested everywhere. Times are in milliseconds.
struct TouchPaths {
    /// For one finger; with several down nothing is a tap, and a pinch may be small
    static let tolerance = 10.0
    static let minStep = 2.0
    static let minInterval: Int64 = 33
    static let piece: Int64 = 500
    /// Per finger and gesture: about 20 s of steady movement
    static let maxPoints = 600

    private struct Finger {
        var pointer: Int
        var start: WireframeTouchPoint
        var last: WireframeTouchPoint
        var waiting: [WireframeTouchPoint] = []
        var count = 0
        var moving = false
        /// Not over a text field: only where it began is told
        var hidden: Bool
    }

    private var fingers: [Int: Finger] = [:]

    var isEmpty: Bool { fingers.isEmpty }
    /// Whether a finger has left the place it came down on
    var moving: Bool { fingers.values.contains(where: \.moving) }

    /// `hidden`: the finger came down where its path must not be recorded
    mutating func began(id: Int, at point: WireframeTouchPoint, hidden: Bool = false) -> [WireframePointerEvent] {
        var events = finish(id: id, at: nil, action: .cancel)
        let used = Set(fingers.values.map(\.pointer))
        let pointer = (0...used.count).first { !used.contains($0) } ?? used.count
        fingers[id] = Finger(pointer: pointer, start: point, last: point, hidden: hidden)
        events.append(WireframePointerEvent(pointer: pointer, action: .start, point: point))
        return events
    }

    mutating func moved(id: Int, to point: WireframeTouchPoint) -> [WireframePointerEvent] {
        guard var finger = fingers[id], !finger.hidden else { return [] }
        guard Self.accept(point, in: &finger, last: false, alone: fingers.count == 1) else { return [] }
        var events: [WireframePointerEvent] = []
        if let first = finger.waiting.first, point.timestampMs - first.timestampMs >= Self.piece {
            events.append(WireframePointerEvent(pointer: finger.pointer, path: finger.waiting))
            finger.waiting = []
        }
        fingers[id] = finger
        return events
    }

    mutating func ended(id: Int, at point: WireframeTouchPoint, tap: Bool = false) -> [WireframePointerEvent] {
        let pointer = fingers[id]?.pointer
        var events = finish(id: id, at: point, action: .end)
        if tap, let pointer { events.append(WireframePointerEvent(pointer: pointer, action: .click, point: point)) }
        return events
    }

    mutating func cancelled(id: Int, at point: WireframeTouchPoint) -> [WireframePointerEvent] {
        finish(id: id, at: point, action: .cancel)
    }

    private mutating func finish(id: Int, at point: WireframeTouchPoint?, action: WireframePointerEvent.Action) -> [WireframePointerEvent] {
        let alone = fingers.count == 1
        guard var finger = fingers.removeValue(forKey: id) else { return [] }
        var end = point ?? finger.last
        if finger.hidden {
            end.x = finger.start.x
            end.y = finger.start.y
        } else {
            _ = Self.accept(end, in: &finger, last: true, alone: alone)
        }
        var events: [WireframePointerEvent] = []
        if !finger.waiting.isEmpty { events.append(WireframePointerEvent(pointer: finger.pointer, path: finger.waiting)) }
        events.append(WireframePointerEvent(pointer: finger.pointer, action: action, point: end))
        return events
    }

    private static func accept(_ point: WireframeTouchPoint, in finger: inout Finger, last: Bool, alone: Bool) -> Bool {
        guard finger.count < maxPoints else { return false }
        if !finger.moving {
            guard distance(finger.start, point) > (alone ? tolerance : minStep) else { return false }
            finger.moving = true
        }
        let step = distance(finger.last, point)
        guard step > 0, last || (step >= minStep && point.timestampMs - finger.last.timestampMs >= minInterval) else { return false }
        finger.last = point
        finger.count += 1
        finger.waiting.append(point)
        return true
    }

    private static func distance(_ a: WireframeTouchPoint, _ b: WireframeTouchPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }
}
