#if canImport(UIKit)
import Foundation
import QuartzCore
import TelemetryKit
import UIKit

/// Styling, classification helpers and tab-bar handling of the wireframe walker.
@MainActor
extension WireframeCapture {
    static func extractStyle(for view: UIView, role: WireframeRole, blocked: Bool) -> WireframeStyle? {
        let traits = view.traitCollection
        var style = WireframeStyle()
        style.isHeading = view.accessibilityTraits.contains(.header)

        if role != .switch {
            let viewBackground = cssColor(view.backgroundColor, traitCollection: traits)
                ?? cssColor(view.layer.backgroundColor)
            let buttonBackground = (view as? UIButton).flatMap {
                cssColor($0.configuration?.background.backgroundColor ?? $0.configuration?.baseBackgroundColor,
                         traitCollection: traits)
            }
            style.backgroundColor = viewBackground ?? buttonBackground ?? filledButtonTint(view as? UIButton)
        }

        if view.layer.cornerRadius > 0.01 {
            style.cornerRadius = Double(view.layer.cornerRadius)
        } else if let button = view as? UIButton, let radius = button.configuration?.background.cornerRadius, radius > 0.01 {
            style.cornerRadius = Double(radius)
        }

        if view.layer.borderWidth > 0.01 {
            style.borderWidth = Double(view.layer.borderWidth)
            style.borderColor = cssColor(view.layer.borderColor)
        }

        if !blocked {
            if let label = view as? UILabel {
                style.textColor = cssColor(label.textColor, traitCollection: traits)
                if let font = label.font {
                    style.fontSize = Double(font.pointSize)
                    style.fontWeight = cssFontWeight(for: font)
                }
                style.textAlign = cssTextAlign(label.textAlignment, for: view)
            } else if let button = view as? UIButton {
                style.textColor = cssColor(button.titleColor(for: button.state)
                    ?? button.titleLabel?.textColor
                    ?? button.configuration?.baseForegroundColor, traitCollection: traits)
                if let font = button.titleLabel?.font {
                    style.fontSize = Double(font.pointSize)
                    style.fontWeight = cssFontWeight(for: font)
                }
                if let titleLabel = button.titleLabel {
                    style.textAlign = cssTextAlign(titleLabel.textAlignment, for: view)
                }
            } else if let field = view as? UITextField {
                style.textColor = cssColor(field.textColor, traitCollection: traits)
                if let font = field.font {
                    style.fontSize = Double(font.pointSize)
                    style.fontWeight = cssFontWeight(for: font)
                }
                style.textAlign = cssTextAlign(field.textAlignment, for: view)
            } else if let textView = view as? UITextView {
                style.textColor = cssColor(textView.textColor, traitCollection: traits)
                if let font = textView.font {
                    style.fontSize = Double(font.pointSize)
                    style.fontWeight = cssFontWeight(for: font)
                }
                style.textAlign = cssTextAlign(textView.textAlignment, for: view)
            }
        }

        return style.isEmpty ? nil : style
    }

    /// A `UIButton.Configuration.filled()` button has no background colour of its own (the tint is applied when it draws),
    /// so a button with a configuration, no colour and a light title is a filled one: its background is the tint.
    static func filledButtonTint(_ button: UIButton?) -> String? {
        guard let button, button.configuration != nil else { return nil }
        let traits = button.traitCollection
        guard let foreground = (button.configuration?.baseForegroundColor ?? button.titleColor(for: .normal))?.resolvedColor(with: traits),
              isLight(foreground) else { return nil }
        return cssColor(button.tintColor, traitCollection: traits)
    }

    static func isLight(_ color: UIColor) -> Bool {
        var white: CGFloat = 0, alpha: CGFloat = 0
        if color.getWhite(&white, alpha: &alpha) { return white > 0.85 && alpha > 0.5 }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &alpha) else { return false }
        return (0.299 * r + 0.587 * g + 0.114 * b) > 0.85 && alpha > 0.5
    }

    static func cssColor(_ color: UIColor?, traitCollection: UITraitCollection) -> String? {
        guard let color else { return nil }
        return cssColor(color.resolvedColor(with: traitCollection).cgColor)
    }

    static func cssColor(_ cgColor: CGColor?) -> String? {
        guard let cgColor,
              let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = cgColor.colorSpace?.name == srgb.name
                ? cgColor
                : cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
              let components = converted.components, components.count >= 3 else {
            return nil
        }
        let alpha = converted.alpha
        guard alpha > 0.01 else { return nil }
        let r = Int((min(1, max(0, components[0])) * 255).rounded())
        let g = Int((min(1, max(0, components[1])) * 255).rounded())
        let b = Int((min(1, max(0, components[2])) * 255).rounded())
        if alpha >= 0.995 {
            return String(format: "#%02x%02x%02x", r, g, b)
        }
        let hundredths = min(99, max(1, Int((alpha * 100).rounded())))
        let alphaString = hundredths % 10 == 0 ? "0.\(hundredths / 10)" : String(format: "0.%02d", hundredths)
        return "rgba(\(r),\(g),\(b),\(alphaString))"
    }

    static func cssFontWeight(for font: UIFont) -> Int? {
        let traits = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        if let rawWeight = traits?[.weight] as? CGFloat {
            switch rawWeight {
            case ..<((UIFont.Weight.ultraLight.rawValue + UIFont.Weight.thin.rawValue) / 2): return 100
            case ..<((UIFont.Weight.thin.rawValue + UIFont.Weight.light.rawValue) / 2): return 200
            case ..<((UIFont.Weight.light.rawValue + UIFont.Weight.regular.rawValue) / 2): return 300
            case ..<((UIFont.Weight.regular.rawValue + UIFont.Weight.medium.rawValue) / 2): return 400
            case ..<((UIFont.Weight.medium.rawValue + UIFont.Weight.semibold.rawValue) / 2): return 500
            case ..<((UIFont.Weight.semibold.rawValue + UIFont.Weight.bold.rawValue) / 2): return 600
            case ..<((UIFont.Weight.bold.rawValue + UIFont.Weight.heavy.rawValue) / 2): return 700
            case ..<((UIFont.Weight.heavy.rawValue + UIFont.Weight.black.rawValue) / 2): return 800
            default: return 900
            }
        }
        if font.fontDescriptor.symbolicTraits.contains(.traitBold) { return 700 }
        return nil
    }

    static func cssTextAlign(_ alignment: NSTextAlignment, for view: UIView) -> String? {
        switch alignment {
        case .left: "left"
        case .center: "center"
        case .right: "right"
        case .justified: "justify"
        case .natural: view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? "right" : "left"
        @unknown default: nil
        }
    }

    static func isInternalMarkerView(_ view: UIView) -> Bool {
        if view is TapMarkerView { return true }
        #if canImport(SwiftUI)
        if view is ReplayMarkerView { return true }
        #endif
        return false
    }

    /// `unmasked`: the text sits under an identifier of `ReplayConfiguration.unmaskedIdentifiers` (never true for text input).
    static func classifyText(_ rawText: String, safeLabels: Set<String>, unmasked: Bool = false)
        -> (label: String?, maskedLength: Int, unmasked: Bool) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, 0, false) }
        if safeLabels.contains(rawText) { return (rawText, 0, false) }
        let normalized = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !normalized.isEmpty, safeLabels.contains(normalized) { return (normalized, 0, false) }
        if unmasked, !normalized.isEmpty { return (normalized, 0, true) }
        return (nil, WireframeNode.bucketLength(rawText.count), false)
    }

    static func blockedRole(for view: UIView) -> WireframeRole? {
        if view is UIImageView { return .image }
        if isInstance(view, ofClassNamed: "WKWebView") { return .webview }
        if isInstance(view, ofClassNamed: "MTKView") { return .video }
        if isBlockedLayer(view.layer) || containsNonViewBlockedLayer(view.layer, depth: 0) { return .video }
        return nil
    }

    static func containsNonViewBlockedLayer(_ layer: CALayer, depth: Int) -> Bool {
        guard depth < 4, let sublayers = layer.sublayers else { return false }
        for sublayer in sublayers where !(sublayer.delegate is UIView) {
            if isBlockedLayer(sublayer) || containsNonViewBlockedLayer(sublayer, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    static func isBlockedLayer(_ layer: CALayer) -> Bool {
        layer is CAMetalLayer
            || isInstance(layer, ofClassNamed: "AVPlayerLayer")
            || isInstance(layer, ofClassNamed: "AVSampleBufferDisplayLayer")
    }

    static func isInstance(_ object: AnyObject, ofClassNamed className: String) -> Bool {
        guard let target = NSClassFromString(className) else { return false }
        return object.isKind(of: target)
    }

    static func accessibilityState(for view: UIView) -> Set<NodeState> {
        var state: Set<NodeState> = []
        let traits = view.accessibilityTraits
        if traits.contains(.notEnabled) { state.insert(.disabled) }
        if traits.contains(.selected) { state.insert(.selected) }
        if view.isFocused { state.insert(.focused) }
        return state
    }

    static func buttonTitle(_ button: UIButton) -> String? {
        if let title = button.currentTitle, !title.isEmpty { return title }
        if let configTitle = button.configuration?.title, !configTitle.isEmpty { return configTitle }
        return nil
    }

    static func isHostingView(_ view: UIView) -> Bool {
        let name = String(describing: type(of: view))
        return name.contains("HostingView") || name.contains("BarItemHost")
    }

    static func isBarBackground(_ view: UIView) -> Bool {
        String(describing: type(of: view)).contains("_UIBarBackground")
    }

    static func isActivityIndicator(_ view: UIView) -> Bool {
        view is UIActivityIndicatorView || String(describing: type(of: view)).contains("ActivityIndicator")
    }

    static func isNavigationTitleControl(className: String) -> Bool {
        className.contains("NavigationBarTitle") || className.contains("NavigationBarLargeTitle")
    }

    static func isTabButton(className: String) -> Bool {
        className.contains("TabButton") || className.contains("TabBarButton")
    }

    static func rectsApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    static func isDescendantOfClass(matching substring: String, view: UIView) -> Bool {
        var current = view.superview
        while let parent = current {
            if String(describing: type(of: parent)).contains(substring) { return true }
            current = parent.superview
        }
        return false
    }

    static func shouldSkipInTabBar(_ view: UIView, rootTabBar: UITabBar) -> Bool {
        guard view !== rootTabBar else { return false }
        let className = String(describing: type(of: view))
        let internalTokens = ["Glass", "Lens", "Mask", "Backdrop", "DestOut", "Portal", "SDF"]
        if internalTokens.contains(where: { className.contains($0) }) { return true }
        if className.contains("Platter"), !hasTabControlDescendant(view) { return true }
        if !(view is UILabel), !(view is UIControl), isOpaqueDarkOverlay(view) { return true }
        return false
    }

    static func hasTabControlDescendant(_ view: UIView) -> Bool {
        for subview in view.subviews {
            if subview is UIControl || isTabButton(className: String(describing: type(of: subview))) {
                return true
            }
            if hasTabControlDescendant(subview) { return true }
        }
        return false
    }

    static func isOpaqueDarkOverlay(_ view: UIView) -> Bool {
        let color = view.backgroundColor?.resolvedColor(with: view.traitCollection).cgColor
            ?? view.layer.backgroundColor
        guard let cgColor = color, let components = srgbComponents(of: cgColor) else { return false }
        return components.alpha >= 0.85 && components.r <= 0.08 && components.g <= 0.08 && components.b <= 0.08
    }

    static func findTabSelectionRect(in tabBar: UITabBar, window: UIWindow) -> CGRect? {
        func search(_ root: UIView) -> CGRect? {
            for subview in root.subviews {
                guard !subview.isHidden, subview.alpha > 0.01 else { continue }
                let name = String(describing: type(of: subview))
                if name.contains("_UITabSelectionView") || name.contains("_UILiquidLensView") {
                    let rect = subview.convert(subview.bounds, to: window)
                    if rect.width > 0, rect.height > 0 { return rect }
                }
                if let nested = search(subview) { return nested }
            }
            return nil
        }
        return search(tabBar)
    }

    static func tabItemMatchesSelectedTitle(_ view: UIView, tabBar: UITabBar) -> Bool {
        guard let selectedTitle = tabBar.selectedItem?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selectedTitle.isEmpty else {
            return false
        }
        func findLabel(in root: UIView) -> Bool {
            for subview in root.subviews {
                if let label = subview as? UILabel,
                   label.text?.trimmingCharacters(in: .whitespacesAndNewlines) == selectedTitle {
                    return true
                }
                if findLabel(in: subview) { return true }
            }
            return false
        }
        return findLabel(in: view)
    }

    static func deduplicateTabNodes(in nodes: inout [WireframeNode], activeLensRect: CGRect?) {
        for index in nodes.indices where nodes[index].role != .tab {
            deduplicateTabNodes(in: &nodes[index].children, activeLensRect: activeLensRect)
        }
        var kept: [WireframeNode] = []
        for node in nodes {
            guard node.role == .tab else {
                kept.append(node)
                continue
            }
            if let existingIndex = kept.firstIndex(where: {
                $0.role == .tab && $0.rect.approximatelyEquals(node.rect, tolerance: 4)
            }) {
                let existing = kept[existingIndex]
                // SelectedContentView appears before ContentView in UIKit's iOS 27 platter:
                // keep the SelectedContentView node when selected, otherwise replace with ContentView's unselected copy.
                let isSelectedTab = existing.state.contains(.selected) || node.state.contains(.selected)
                    || (activeLensRect.map { existing.rect.approximatelyEquals(
                        WireframeRect(left: Double($0.origin.x), top: Double($0.origin.y),
                                      width: Double($0.width), height: Double($0.height)),
                        tolerance: 8
                    ) } ?? false)
                if !isSelectedTab {
                    kept[existingIndex] = node
                }
            } else {
                kept.append(node)
            }
        }
        nodes = kept
    }
}
#endif
