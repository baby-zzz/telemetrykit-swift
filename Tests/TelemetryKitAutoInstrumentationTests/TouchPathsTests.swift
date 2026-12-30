import Foundation
import Testing
@testable import TelemetryKit
@testable import TelemetryKitAutoInstrumentation

@Suite struct TouchPathsTests {
    private func at(_ time: Int64, _ x: Double, _ y: Double = 0) -> WireframeTouchPoint { WireframeTouchPoint(timestampMs: time, x: x, y: y) }

    @Test func aTapHasNoPath() {
        var paths = TouchPaths()
        #expect(paths.began(id: 7, at: at(0, 10)).map(\.action) == [.start])
        #expect(paths.moved(id: 7, to: at(40, 14)).isEmpty)
        let end = paths.ended(id: 7, at: at(90, 13), tap: true)
        #expect(end.map(\.action) == [.end, .click])
        #expect(end.last?.points == [at(90, 13)])
        #expect(paths.isEmpty)
    }

    @Test func aFingerMovesOnceItLeftTheTapsTolerance() {
        var paths = TouchPaths()
        _ = paths.began(id: 1, at: at(0, 0))
        _ = paths.moved(id: 1, to: at(40, 5))
        #expect(!paths.moving)
        _ = paths.moved(id: 1, to: at(80, 30))
        #expect(paths.moving)
        _ = paths.ended(id: 1, at: at(120, 60))
        #expect(!paths.moving)
    }

    @Test func aSwipeIsThinnedOutAndKeepsWhereItEnded() {
        var paths = TouchPaths()
        _ = paths.began(id: 1, at: at(0, 0))
        for ms in stride(from: Int64(8), through: 200, by: 8) { #expect(paths.moved(id: 1, to: at(ms, Double(ms))).isEmpty) }
        let end = paths.ended(id: 1, at: at(205, 203))
        #expect(end.map(\.action) == [.move, .end])
        let path = end[0].points
        #expect(path.count >= 4 && path.count <= 8)
        #expect(path.last == at(205, 203))
        #expect(zip(path, path.dropFirst()).allSatisfy { $0.timestampMs < $1.timestampMs })
    }

    @Test func aLongDragGoesOutInPiecesAndHasALimit() {
        var paths = TouchPaths()
        _ = paths.began(id: 1, at: at(0, 0))
        var pieces: [WireframePointerEvent] = []
        for step in 1...2000 { pieces += paths.moved(id: 1, to: at(Int64(step) * 40, Double(step) * 12)) }
        pieces += paths.ended(id: 1, at: at(80_100, 0))
        let moves = pieces.filter { $0.action == .move }
        #expect(moves.count > 10)
        #expect(moves.allSatisfy { $0.points.last!.timestampMs - $0.points.first!.timestampMs <= 600 })
        #expect(moves.map(\.points.count).reduce(0, +) == TouchPaths.maxPoints)
        #expect(pieces.last?.action == .end)
    }

    @Test func twoFingersAreToldApartAndNumbersAreUsedAgain() {
        var paths = TouchPaths()
        #expect(paths.began(id: 11, at: at(0, 100)).first?.pointer == 0)
        #expect(paths.began(id: 22, at: at(10, 200)).first?.pointer == 1)
        _ = paths.moved(id: 11, to: at(60, 60))
        _ = paths.moved(id: 22, to: at(60, 240))
        #expect(paths.ended(id: 11, at: at(100, 50)).map(\.pointer) == [0, 0])
        #expect(paths.began(id: 33, at: at(120, 0)).first?.pointer == 0)
        #expect(paths.cancelled(id: 22, at: at(130, 250)).map(\.action) == [.move, .cancel])
    }

    @Test func aSmallPinchIsFollowedFromItsFirstMovement() {
        var paths = TouchPaths()
        _ = paths.began(id: 1, at: at(0, 100))
        _ = paths.began(id: 2, at: at(0, 110))
        for step in 1...4 { _ = paths.moved(id: 2, to: at(Int64(step) * 40, 110 + Double(step) * 3)) }
        #expect(paths.ended(id: 2, at: at(200, 122)).first?.points.map(\.x) == [113, 116, 119, 122])
    }

    @Test func aFingerOnATextFieldIsNotFollowed() {
        var paths = TouchPaths()
        _ = paths.began(id: 1, at: at(0, 5, 5), hidden: true)
        #expect(paths.moved(id: 1, to: at(50, 90)).isEmpty)
        #expect(paths.ended(id: 1, at: at(100, 120, 80)) == [WireframePointerEvent(pointer: 0, action: .end, point: at(100, 5, 5))])
    }

    @MainActor @Test func aWatchDragWithoutAnEndIsClosedByTheNextOne() {
        let first = TelemetryDrags.changedEvents(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 70, y: 50), at: 0)
        #expect(first.map(\.action) == [.start])
        #expect(TelemetryDrags.changedEvents(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 90, y: 50), at: 50).isEmpty)
        #expect(TelemetryDrags.changedEvents(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 30), at: 900).map(\.action) == [.move, .cancel, .start])
        #expect(TelemetryDrags.endedEvents(at: CGPoint(x: 10, y: 80), time: 1000).map(\.action) == [.move, .end])
    }
}
