#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import UIKit

/// The element kind of a `.telemetryTap` marker, sent as `element_tag`
public enum TelemetryTapElement: String, Sendable {
    case button, `switch`, cell, control, view
}

/// A non-interactive view behind a SwiftUI view that gives it a tap id: the automatic observer asks the markers first
@MainActor
final class TapMarkerView: UIView {
    var id = ""
    var kind = TelemetryTapElement.view.rawValue

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { TapMarkerRegistry.remove(self) } else { TapMarkerRegistry.add(self) }
    }
}

@MainActor
enum TapMarkerRegistry {
    private final class Weak {
        weak var view: TapMarkerView?
        init(_ view: TapMarkerView) { self.view = view }
    }

    private static var markers: [Weak] = []

    static func add(_ view: TapMarkerView) {
        markers.removeAll { $0.view == nil || $0.view === view }
        markers.append(Weak(view))
    }

    static func remove(_ view: TapMarkerView) {
        markers.removeAll { $0.view == nil || $0.view === view }
    }

    /// The smallest marker in `window` that contains `point` (window coordinates)
    static func marker(in window: UIWindow, at point: CGPoint) -> TapMarkerView? {
        var best: TapMarkerView?
        var bestArea = CGFloat.greatestFiniteMagnitude
        for entry in markers {
            guard let view = entry.view, view.window === window, !view.bounds.isEmpty else { continue }
            guard view.bounds.contains(view.convert(point, from: window)) else { continue }
            let area = view.bounds.width * view.bounds.height
            if area < bestArea {
                best = view
                bestArea = area
            }
        }
        return best
    }
}

private struct TapMarker: UIViewRepresentable {
    let id: String
    let tag: TelemetryTapElement

    func makeUIView(context: Context) -> TapMarkerView {
        let view = TapMarkerView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.backgroundColor = .clear
        view.id = id
        view.kind = tag.rawValue
        return view
    }

    func updateUIView(_ view: TapMarkerView, context: Context) {
        view.id = id
        view.kind = tag.rawValue
    }
}

extension View {
    /// Names this view for the automatic tap tracking: a tap on it records `click` with `element_id` = `id` (through the
    /// `TapIds` policy) and `element_tag` = `element`. `id` is a constant, never data. The explicit path for SwiftUI, where an
    /// `accessibilityIdentifier` is not visible to the observer's hit test.
    public func telemetryTap(_ id: StaticString, element: TelemetryTapElement = .button) -> some View {
        background(TapMarker(id: "\(id)", tag: element))
    }
}
#endif
