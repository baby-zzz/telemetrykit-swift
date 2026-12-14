#if canImport(UIKit)
import Foundation
import QuartzCore
import TelemetryKit
import UIKit

private enum OcclusionKey {
    nonisolated(unsafe) static var color: UInt8 = 0
}

public extension UIView {
    /// Declares this view an opaque layer that hides what is drawn beneath it (a sign-in shield, a privacy screen).
    /// The session replay wireframe draws the view's bounds in `background`, fully opaque, above everything drawn before it
    /// and below the view's own content. Pass nil to remove the declaration.
    @MainActor
    func telemetryReplayOccludes(_ background: UIColor?) {
        objc_setAssociatedObject(self, &OcclusionKey.color, background, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

extension UIView {
    var replayOcclusionColor: UIColor? {
        objc_getAssociatedObject(self, &OcclusionKey.color) as? UIColor
    }
}

extension WireframeCapture {
    /// Items in draw order: later items are drawn on top. UIKit keeps sibling order, `zPosition` lifts an item above its siblings.
    static func drawOrdered<T>(_ items: [T], zPosition: (T) -> CGFloat) -> [T] {
        items.enumerated().sorted { lhs, rhs in
            let lhsZ = zPosition(lhs.element)
            let rhsZ = zPosition(rhs.element)
            return lhsZ == rhsZ ? lhs.offset < rhs.offset : lhsZ < rhsZ
        }.map(\.element)
    }

    static func drawOrdered(_ views: [UIView]) -> [UIView] {
        drawOrdered(views) { $0.layer.zPosition }
    }

    static func drawOrdered(_ layers: [CALayer]) -> [CALayer] {
        drawOrdered(layers) { $0.zPosition }
    }

    /// The same colour as a fully opaque CSS colour.
    static func opaqueCSSColor(_ color: UIColor, traitCollection: UITraitCollection) -> String? {
        cssColor(color.resolvedColor(with: traitCollection).withAlphaComponent(1), traitCollection: traitCollection)
    }

    /// A view declared with `telemetryReplayOccludes` becomes a container with an opaque background colour.
    static func applyOcclusion(to view: UIView, classification: Classification) -> Classification {
        guard let color = view.replayOcclusionColor,
              let css = opaqueCSSColor(color, traitCollection: view.traitCollection) else {
            return classification
        }
        var info = classification
        var style = info.style ?? WireframeStyle()
        style.backgroundColor = css
        info.style = style
        info.blocked = false
        info.shouldRecurse = true
        if info.role != .container, info.role != .dialog, info.role != .sheet { info.role = .container }
        return info
    }

    /// Marker views are never drawn themselves; a SwiftUI `.telemetryReplayOccludes` marker is the one exception.
    static func occluderNodes(for view: UIView, in window: UIWindow, clipRect: CGRect,
                              nextZIndex: inout Int, nextID: inout Int) -> [WireframeNode] {
        #if canImport(SwiftUI)
        guard let marker = view as? ReplayMarkerView, let color = marker.occludesColor,
              let css = opaqueCSSColor(color, traitCollection: marker.traitCollection) else {
            return []
        }
        let cgRect = view.convert(view.bounds, to: window)
        guard cgRect.width > 0.5, cgRect.height > 0.5, cgRect.intersects(clipRect) else { return [] }
        let id = nextID
        nextID += 1
        let z = nextZIndex
        nextZIndex += 1
        return [WireframeNode(id: id, role: .container, rect: WireframeRect(left: Double(cgRect.origin.x), top: Double(cgRect.origin.y),
                                            width: Double(cgRect.width), height: Double(cgRect.height)), zIndex: z,
                              style: WireframeStyle(backgroundColor: css))]
        #else
        return []
        #endif
    }
}
#endif
