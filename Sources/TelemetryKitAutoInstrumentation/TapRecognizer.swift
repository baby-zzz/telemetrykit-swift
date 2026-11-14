import Foundation

/// Recognises a tap from a stream of touch phases: one finger, began to ended, little movement, short. Pure (no UIKit),
/// so it is tested everywhere; the observer feeds it the touches it sees and never alters them.
struct TapRecognizer {
    enum Phase { case began, moved, ended, cancelled }

    struct Tap: Equatable {
        var x: Double
        var y: Double
    }

    static let maxMovement = 10.0
    static let maxDuration = 0.5

    private struct Start {
        var x: Double
        var y: Double
        var time: Double
    }

    private var active: [Int: Start] = [:]
    /// A second finger came down: nothing in this gesture is a tap
    private var multiTouch = false

    /// `time` in seconds (monotonic, like `UITouch.timestamp`). Returns the tap when `.ended` completes one.
    mutating func handle(id: Int, phase: Phase, x: Double, y: Double, time: Double) -> Tap? {
        switch phase {
        case .began:
            if !active.isEmpty { multiTouch = true }
            active[id] = Start(x: x, y: y, time: time)
            return nil
        case .moved:
            if let start = active[id], Self.distance(start, x, y) > Self.maxMovement { active[id] = nil }
            return nil
        case .cancelled:
            active[id] = nil
            finish()
            return nil
        case .ended:
            let start = active.removeValue(forKey: id)
            let wasMulti = multiTouch
            finish()
            guard let start, !wasMulti, time - start.time <= Self.maxDuration, Self.distance(start, x, y) <= Self.maxMovement else { return nil }
            return Tap(x: x, y: y)
        }
    }

    private mutating func finish() {
        if active.isEmpty { multiTouch = false }
    }

    private static func distance(_ start: Start, _ x: Double, _ y: Double) -> Double {
        ((x - start.x) * (x - start.x) + (y - start.y) * (y - start.y)).squareRoot()
    }
}
