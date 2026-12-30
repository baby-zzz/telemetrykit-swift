#if canImport(UIKit) && !os(watchOS)
import Foundation
import ObjectiveC
import TelemetryKit
import UIKit

/// What a tap landed on
struct TapTarget: Equatable {
    var id: String?
    var tag: String
    var window: String
}

/// Taps: a one-time exchange of `UIApplication.sendEvent(_:)` that watches touch events and always forwards them
/// unchanged. A tap is recognised by `TapRecognizer`; the view under it, or its nearest ancestor with an
/// `accessibilityIdentifier` (or a `.telemetryTap` marker), gives `element_id`; `element_tag` is the nearest button, switch,
/// cell or control above the hit view, else `view`. A tap with neither an id nor such an ancestor records nothing.
@MainActor
enum TapObserver {
    private static var installed = false
    private static var recognizer = TapRecognizer()
    private static var paths = TouchPaths()
    static var ids: TapIds = .automatic
    private static var recordTaps = true
    private static var replayEnabled = false

    static func install(ids: TapIds, recordTaps: Bool = true, sessionReplay: Bool = false) {
        self.ids = ids
        if !installed {
            self.recordTaps = recordTaps
            replayEnabled = sessionReplay
        } else {
            self.recordTaps = self.recordTaps || recordTaps
            replayEnabled = replayEnabled || sessionReplay
        }
        guard !installed else { return }
        guard let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
              let replacement = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.tk_sendEvent(_:))) else { return }
        installed = true
        method_exchangeImplementations(original, replacement)
    }

    static func observe(_ event: UIEvent) {
        guard event.type == .touches, let touches = event.allTouches else { return }
        for touch in touches {
            let phase: TapRecognizer.Phase
            switch touch.phase {
            case .began: phase = .began
            case .moved: phase = .moved
            case .ended: phase = .ended
            case .cancelled: phase = .cancelled
            default: continue
            }
            guard let window = touch.window else { continue }
            let point = touch.location(in: window)
            let id = ObjectIdentifier(touch).hashValue
            let tap = recognizer.handle(id: id, phase: phase, x: Double(point.x), y: Double(point.y), time: touch.timestamp)
            if replayEnabled { replay(id: id, phase: phase, point: point, uptime: touch.timestamp, tap: tap != nil, in: window) }
            guard recordTaps, let tap else { continue }
            guard let target = target(in: window, at: CGPoint(x: tap.x, y: tap.y)) else { continue }
            Telemetry.event("click", ["element_id": ids.resolve(target.id), "element_tag": target.tag, "element_class": target.window])
        }
    }

    private static func replay(id: Int, phase: TapRecognizer.Phase, point: CGPoint, uptime: Double, tap: Bool, in window: UIWindow) {
        // Where a finger goes on a keyboard is what it types
        guard !isKeyboard(windowClass: NSStringFromClass(type(of: window))) else { return }
        let age = max(0, ProcessInfo.processInfo.systemUptime - uptime)
        let at = WireframeTouchPoint(timestampMs: Int64(((Date().timeIntervalSince1970 - age) * 1000).rounded()), x: Double(point.x), y: Double(point.y))
        let events: [WireframePointerEvent]
        switch phase {
        case .began: events = paths.began(id: id, at: at, hidden: TelemetryReplay.client?.isInput(x: at.x, y: at.y) ?? false)
        case .moved: events = paths.moved(id: id, to: at)
        case .ended: events = paths.ended(id: id, at: at, tap: tap)
        case .cancelled: events = paths.cancelled(id: id, at: at)
        }
        ReplayCaptureCoordinator.handlePointers(events, moving: phase == .moved && paths.moving, finished: phase == .ended)
    }

    static func isKeyboard(windowClass name: String) -> Bool { name.contains("Keyboard") || name.contains("UITextEffectsWindow") }

    static func target(in window: UIWindow, at point: CGPoint) -> TapTarget? {
        if let marker = TapMarkerRegistry.marker(in: window, at: point) {
            return TapTarget(id: marker.id, tag: marker.kind, window: windowKind(window, from: marker))
        }
        let hit = window.hitTest(point, with: nil)
        var id: String?
        var tag: String?
        var view = hit
        while let current = view {
            if id == nil, let identifier = current.accessibilityIdentifier, !identifier.isEmpty { id = identifier }
            if tag == nil { tag = elementTag(current) }
            view = current.superview
        }
        guard id != nil || tag != nil else { return nil }
        return TapTarget(id: id, tag: tag ?? "view", window: windowKind(window, from: hit))
    }

    static func elementTag(_ view: UIView) -> String? {
        switch view {
        case is UIButton: "button"
        case is UISwitch: "switch"
        case is UITableViewCell, is UICollectionViewCell: "cell"
        case is UIControl: "control"
        default: nil
        }
    }

    /// `alert` for an alert controller or a window above the app's normal level, `sheet` for a presented controller, else `main`
    static func windowKind(_ window: UIWindow, from view: UIView?) -> String {
        var responder: UIResponder? = view
        while let current = responder, !(current is UIViewController) { responder = current.next }
        var controller = responder as? UIViewController
        var presented = false
        while let current = controller {
            if current is UIAlertController { return "alert" }
            if current.presentingViewController != nil { presented = true }
            controller = current.parent
        }
        if window.windowLevel > .normal { return "alert" }
        return presented ? "sheet" : "main"
    }
}

extension UIApplication {
    /// After the exchange this is `sendEvent(_:)`'s body: it observes before the event is delivered (the view hierarchy is
    /// then still the one the user touched), and always forwards it
    @objc fileprivate func tk_sendEvent(_ event: UIEvent) {
        TapObserver.observe(event)
        tk_sendEvent(event)
    }
}
#endif
