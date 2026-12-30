#if canImport(UIKit) && !os(watchOS)
import Foundation
import QuartzCore
import TelemetryKit
import UIKit

/// SwiftUI hosting view extraction: sublayers, delegate views and accessibility marker merge.
@MainActor
extension WireframeCapture {
    // MARK: - SwiftUI Hosting View Extraction (CALayer + Accessibility + Marker Merge)

    static func captureHostingChildren(of view: UIView, in window: UIWindow, clipRect: CGRect,
                                       context: CaptureContext, nextZIndex: inout Int,
                                       nextID: inout Int, claimedMarkers: inout Set<Int>) -> [WireframeNode] {
        var entries: [WireframeNode] = []
        var visitedSubviews: Set<ObjectIdentifier> = []
        var context = context
        #if canImport(SwiftUI)
        // an unblocked marker whose id is unmasked covers the text drawn inside its frame
        if context.unmaskedIdentifiers != .none {
            for marker in ReplayMarkerRegistry.entries(in: window, under: view, excluding: claimedMarkers)
            where !marker.blocked && context.unmaskedIdentifiers.matches(marker.identifier)
                && !(marker.identifier.map { context.blockedIdentifiers.contains($0) } ?? false) {
                context.unmaskRects.append(CGRect(x: marker.rect.left, y: marker.rect.top, width: marker.rect.width, height: marker.rect.height))
            }
        }
        #endif

        walkHostingSublayers(
            of: view.layer,
            hostingView: view,
            in: window,
            clipRect: clipRect,
            context: context,
            visitedSubviews: &visitedSubviews,
            entries: &entries,
            nextZIndex: &nextZIndex,
            nextID: &nextID,
            claimedMarkers: &claimedMarkers
        )

        for subview in drawOrdered(view.subviews) {
            let objID = ObjectIdentifier(subview)
            guard !visitedSubviews.contains(objID) else { continue }
            visitedSubviews.insert(objID)
            entries.append(contentsOf: captureView(
                subview,
                in: window,
                clipRect: clipRect,
                context: context,
                nextZIndex: &nextZIndex,
                nextID: &nextID,
                claimedMarkers: &claimedMarkers
            ))
        }

        let axElements = collectAccessibilityElements(from: view)
        if !axElements.isEmpty {
            mergeAccessibilityElements(
                axElements,
                in: window,
                clipRect: clipRect,
                context: context,
                into: &entries,
                nextZIndex: &nextZIndex,
                nextID: &nextID
            )
        }

        #if canImport(SwiftUI)
        let maxChildZ = entries.map(\.zIndex).max() ?? (nextZIndex - 1)
        let baseZ = max(nextZIndex, maxChildZ + 1) + 100
        let markers = ReplayMarkerRegistry.entries(
            in: window,
            under: view,
            excluding: claimedMarkers,
            baseZ: baseZ
        )
        for marker in markers { claimedMarkers.insert(marker.markerID) }
        var merged = ReplayMarkerTree.merge(uiKitChildren: entries, markers: markers, nextID: &nextID)
        let blockedMarkerRects = markers.filter(\.blocked).map(\.rect)
        if !blockedMarkerRects.isEmpty {
            merged.removeAll { node in
                !node.blocked && blockedMarkerRects.contains { $0.contains(node.rect, tolerance: 2) }
            }
        }
        let maxMergedZ = maxZIndex(in: merged)
        if maxMergedZ >= nextZIndex {
            nextZIndex = maxMergedZ + 1
        }
        return merged
        #else
        return entries
        #endif
    }

    static func walkHostingSublayers(of layer: CALayer, hostingView: UIView, in window: UIWindow,
                                     clipRect: CGRect, context: CaptureContext,
                                     visitedSubviews: inout Set<ObjectIdentifier>,
                                     entries: inout [WireframeNode], nextZIndex: inout Int,
                                     nextID: inout Int, claimedMarkers: inout Set<Int>) {
        guard let sublayers = layer.sublayers.map(drawOrdered) else { return }
        for sublayer in sublayers {
            guard !sublayer.isHidden, sublayer.opacity > 0.01 else { continue }

            if let subview = sublayer.delegate as? UIView, subview !== hostingView {
                visitHostingDelegateView(
                    subview,
                    hostingView: hostingView,
                    in: window,
                    clipRect: clipRect,
                    context: context,
                    visitedSubviews: &visitedSubviews,
                    entries: &entries,
                    nextZIndex: &nextZIndex,
                    nextID: &nextID,
                    claimedMarkers: &claimedMarkers
                )
                continue
            }

            let cgRect = window.layer.convert(sublayer.bounds, from: sublayer)
            guard !cgRect.isNull, !cgRect.isEmpty,
                  cgRect.width.isFinite, cgRect.height.isFinite,
                  cgRect.width > 0.5, cgRect.height > 0.5,
                  cgRect.intersects(clipRect) else {
                continue
            }

            let wireRect = WireframeRect(
                left: Double(cgRect.origin.x),
                top: Double(cgRect.origin.y),
                width: Double(cgRect.width),
                height: Double(cgRect.height)
            )

            if var node = terminalLayerNode(for: sublayer, cgRect: cgRect, wireRect: wireRect, priorNodes: entries) {
                node.id = nextID
                nextID += 1
                node.zIndex = nextZIndex
                nextZIndex += 1
                entries.append(node)
                visitEmbeddedDelegateViews(
                    in: sublayer,
                    hostingView: hostingView,
                    in: window,
                    clipRect: clipRect,
                    context: context,
                    visitedSubviews: &visitedSubviews,
                    entries: &entries,
                    nextZIndex: &nextZIndex,
                    nextID: &nextID,
                    claimedMarkers: &claimedMarkers
                )
                continue
            }

            if let style = extractLayerStyle(sublayer) {
                let id = nextID; nextID += 1
                let z = nextZIndex; nextZIndex += 1
                entries.append(WireframeNode(
                    id: id,
                    role: .container,
                    rect: wireRect,
                    zIndex: z,
                    blocked: false,
                    style: style
                ))
            }

            walkHostingSublayers(
                of: sublayer,
                hostingView: hostingView,
                in: window,
                clipRect: clipRect,
                context: context,
                visitedSubviews: &visitedSubviews,
                entries: &entries,
                nextZIndex: &nextZIndex,
                nextID: &nextID,
                claimedMarkers: &claimedMarkers
            )
        }
    }

    /// The node (with placeholder id and z-index) for a layer that is a leaf of the wireframe: blocked media, images,
    /// small shapes and drawn text or icons. Nil for plain container layers, which the walker descends into.
    static func terminalLayerNode(for sublayer: CALayer, cgRect: CGRect, wireRect: WireframeRect,
                                  priorNodes: [WireframeNode]) -> WireframeNode? {
        let layerClass = String(describing: type(of: sublayer))
        let isSmall = cgRect.width <= 36 && cgRect.height <= 36
        if isBlockedLayer(sublayer) {
            return WireframeNode(id: 0, role: .video, rect: wireRect, zIndex: 0, blocked: true, style: extractLayerStyle(sublayer))
        }
        if layerClass.contains("ImageLayer") {
            return WireframeNode(id: 0, role: isSmall ? .icon : .image, rect: wireRect, zIndex: 0,
                                 blocked: !isSmall, style: extractLayerStyle(sublayer))
        }
        if layerClass.contains("ColorShapeLayer"), isSmall {
            return WireframeNode(id: 0, role: .icon, rect: wireRect, zIndex: 0, blocked: false, style: extractLayerStyle(sublayer))
        }
        if layerClass.contains("CGDrawingLayer") {
            return drawingLayerNode(for: sublayer, cgRect: cgRect, wireRect: wireRect, priorNodes: priorNodes)
        }
        return nil
    }

    /// A drawn glyph: a small one is an icon, a larger one stands for masked text.
    static func drawingLayerNode(for sublayer: CALayer, cgRect: CGRect, wireRect: WireframeRect,
                                 priorNodes: [WireframeNode]) -> WireframeNode {
        if cgRect.width <= 22 && cgRect.height <= 24 {
            return WireframeNode(id: 0, role: .icon, rect: wireRect, zIndex: 0, blocked: false, style: extractLayerStyle(sublayer))
        }
        let estimatedLines = max(1.0, floor(cgRect.height / 20.0))
        let approxChars = max(4, Int((cgRect.width / 8.0) * estimatedLines))
        let bucket = WireframeNode.bucketLength(approxChars)
        var style = extractLayerStyle(sublayer) ?? WireframeStyle()
        if isOverDarkBackground(wireRect, priorNodes: priorNodes) {
            style.textColor = "#ffffff"
        }
        return WireframeNode(id: 0, role: .text, rect: wireRect, zIndex: 0, maskedTextLength: bucket,
                             blocked: false, style: style.isEmpty ? nil : style)
    }

    static func visitEmbeddedDelegateViews(in layer: CALayer, hostingView: UIView, in window: UIWindow,
                                           clipRect: CGRect, context: CaptureContext,
                                           visitedSubviews: inout Set<ObjectIdentifier>,
                                           entries: inout [WireframeNode], nextZIndex: inout Int,
                                           nextID: inout Int, claimedMarkers: inout Set<Int>) {
        guard let sublayers = layer.sublayers.map(drawOrdered) else { return }
        for sublayer in sublayers {
            guard !sublayer.isHidden, sublayer.opacity > 0.01 else { continue }
            if let subview = sublayer.delegate as? UIView, subview !== hostingView {
                visitHostingDelegateView(
                    subview,
                    hostingView: hostingView,
                    in: window,
                    clipRect: clipRect,
                    context: context,
                    visitedSubviews: &visitedSubviews,
                    entries: &entries,
                    nextZIndex: &nextZIndex,
                    nextID: &nextID,
                    claimedMarkers: &claimedMarkers
                )
            } else {
                visitEmbeddedDelegateViews(
                    in: sublayer,
                    hostingView: hostingView,
                    in: window,
                    clipRect: clipRect,
                    context: context,
                    visitedSubviews: &visitedSubviews,
                    entries: &entries,
                    nextZIndex: &nextZIndex,
                    nextID: &nextID,
                    claimedMarkers: &claimedMarkers
                )
            }
        }
    }

    static func visitHostingDelegateView(_ subview: UIView, hostingView: UIView, in window: UIWindow,
                                         clipRect: CGRect, context: CaptureContext,
                                         visitedSubviews: inout Set<ObjectIdentifier>,
                                         entries: inout [WireframeNode], nextZIndex: inout Int,
                                         nextID: inout Int, claimedMarkers: inout Set<Int>) {
        guard subview.isDescendant(of: hostingView) else { return }
        var directChild = subview
        while let superview = directChild.superview, superview !== hostingView {
            directChild = superview
        }
        let objID = ObjectIdentifier(directChild)
        guard !visitedSubviews.contains(objID) else { return }
        visitedSubviews.insert(objID)
        entries.append(contentsOf: captureView(
            directChild,
            in: window,
            clipRect: clipRect,
            context: context,
            nextZIndex: &nextZIndex,
            nextID: &nextID,
            claimedMarkers: &claimedMarkers
        ))
    }

    static func extractLayerStyle(_ layer: CALayer) -> WireframeStyle? {
        var style = WireframeStyle()
        style.backgroundColor = cssColor(layer.backgroundColor)
        if layer.cornerRadius > 0.01 {
            style.cornerRadius = Double(layer.cornerRadius)
        }
        if layer.borderWidth > 0.01 {
            style.borderWidth = Double(layer.borderWidth)
            style.borderColor = cssColor(layer.borderColor)
        }
        return style.isEmpty ? nil : style
    }

    static func isOverDarkBackground(_ rect: WireframeRect, priorNodes: [WireframeNode]) -> Bool {
        let cx = rect.left + rect.width / 2
        let cy = rect.top + rect.height / 2
        for node in priorNodes.reversed() {
            guard node.rect.contains(x: cx, y: cy),
                  let hex = node.style?.backgroundColor,
                  let luma = perceivedLuminance(cssColor: hex) else {
                continue
            }
            return luma < 0.45
        }
        return false
    }

    static func perceivedLuminance(cssColor: String) -> Double? {
        if cssColor.hasPrefix("#"), cssColor.count == 7,
           let rgb = UInt32(cssColor.dropFirst(), radix: 16) {
            let r = Double((rgb >> 16) & 0xff) / 255.0
            let g = Double((rgb >> 8) & 0xff) / 255.0
            let b = Double(rgb & 0xff) / 255.0
            return 0.299 * r + 0.587 * g + 0.114 * b
        }
        if cssColor.hasPrefix("rgba(") || cssColor.hasPrefix("rgb("),
           let open = cssColor.firstIndex(of: "("),
           let close = cssColor.lastIndex(of: ")") {
            let parts = cssColor[cssColor.index(after: open)..<close]
                .split(separator: ",")
                .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count >= 3 else { return nil }
            let alpha = parts.count >= 4 ? parts[3] : 1.0
            guard alpha >= 0.6 else { return nil }
            return (0.299 * parts[0] + 0.587 * parts[1] + 0.114 * parts[2]) / 255.0
        }
        return nil
    }

    static func srgbComponents(of cgColor: CGColor) -> (r: CGFloat, g: CGFloat, b: CGFloat, alpha: CGFloat)? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = cgColor.colorSpace?.name == srgb.name
                ? cgColor
                : cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
              let components = converted.components, components.count >= 3 else {
            return nil
        }
        return (components[0], components[1], components[2], converted.alpha)
    }
}
#endif
