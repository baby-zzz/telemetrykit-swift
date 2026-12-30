import Foundation
import TelemetryKit

/// The element kind of a tap, sent as `element_tag`
public enum TelemetryTapElement: String, Sendable {
    case button, `switch`, cell, control, view
}

/// Taps the app reports itself, from the action of the control: for watchOS, where touches cannot be observed. No gesture
/// is added to the view, so a tap can never be delayed or swallowed by telemetry.
public enum TelemetryTaps {
    /// Records `click` with `element_id` = `id` (a constant, never data) and, for a replay, the touch in the middle of the
    /// view declared with `.telemetryReplay(id:)` of the same id (watchOS).
    @MainActor
    public static func record(_ id: StaticString, element: TelemetryTapElement = .button) {
        let id = "\(id)"
        Telemetry.event("click", ["element_id": TapIds.automatic.resolve(id), "element_tag": element.rawValue])
        #if os(watchOS)
        if let point = WatchReplay.centre(of: id) { ReplayCaptureCoordinator.handleTouchEnded(at: point) }
        #endif
    }
}
