#if canImport(UIKit)
import Foundation
import QuartzCore
import TelemetryKit
import UIKit

/// Generic UIKit window/view walker producing a privacy-safe `WireframeSnapshot` on `@MainActor`.
@MainActor
public enum WireframeCapture {
    private struct Classification {
        var role: WireframeRole
        var state: Set<NodeState>
        var label: String?
        var maskedTextLength: Int
        var blocked: Bool
        var icon: String? = nil
        var style: WireframeStyle?
        var shouldRecurse: Bool
    }

    private struct CaptureContext {
        var safeLabels: Set<String>
        var blockedIdentifiers: Set<String>
        var insideBarBackground: Bool = false
        var activeTabBar: UITabBar?
        var activeTabLensRect: CGRect?
        var inSelectedTabContent: Bool = false
    }

    /// Captures all visible windows of the active foreground `UIWindowScene`.
    public static func capture(safeLabels: Set<String> = [], blockedIdentifiers: Set<String> = [],
                               screenName: String? = nil) -> WireframeSnapshot? {
        let windows = activeWindows()
        guard !windows.isEmpty else { return nil }
        let timestampMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        return capture(windows: windows, safeLabels: safeLabels, blockedIdentifiers: blockedIdentifiers,
                       screenName: screenName, timestampMs: timestampMs)
    }

    /// Captures a snapshot from an explicit list of windows (testable without an active scene).
    static func capture(windows: [UIWindow], safeLabels: Set<String> = [], blockedIdentifiers: Set<String> = [],
                        screenName: String? = nil, timestampMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) -> WireframeSnapshot? {
        let visible = windows
            .filter { !$0.isHidden && $0.alpha > 0.01 && !$0.bounds.isEmpty }
            .sorted { $0.windowLevel.rawValue < $1.windowLevel.rawValue }
        guard let baseWindow = visible.first(where: { $0.windowLevel == .normal }) ?? visible.first else {
            return nil
        }

        let viewportWidth = Int(max(0, min(100_000, baseWindow.bounds.width)).rounded())
        let viewportHeight = Int(max(0, min(100_000, baseWindow.bounds.height)).rounded())
        var nextID = 1
        var roots: [WireframeNode] = []

        for (index, window) in visible.enumerated() {
            var claimedMarkers: Set<Int> = []
            var nextZIndex = index * 1000
            let windowRole = rootRole(for: window)
            let context = CaptureContext(safeLabels: safeLabels, blockedIdentifiers: blockedIdentifiers)
            let captured = captureView(
                window,
                in: window,
                clipRect: window.bounds,
                forcedRole: windowRole == .container ? nil : windowRole,
                context: context,
                nextZIndex: &nextZIndex,
                nextID: &nextID,
                claimedMarkers: &claimedMarkers
            )
            roots.append(contentsOf: captured)
            #if canImport(SwiftUI)
            let unmerged = ReplayMarkerRegistry.entries(
                in: window,
                under: nil,
                excluding: claimedMarkers,
                baseZ: nextZIndex + 100
            )
            if !unmerged.isEmpty {
                roots.append(contentsOf: ReplayMarkerTree.buildNodes(from: unmerged, nextID: &nextID))
            }
            #endif
        }

        return WireframeSnapshot(
            timestampMs: timestampMs,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            screenName: screenName ?? Telemetry.currentView,
            roots: roots,
            theme: detectTheme(baseWindow)
        )
    }

    /// Theme of the window's root view controller (a SwiftUI `.preferredColorScheme` override counts), else the window's.
    static func detectTheme(_ window: UIWindow) -> ReplayTheme? {
        let style = window.rootViewController?.view.traitCollection.userInterfaceStyle ?? window.traitCollection.userInterfaceStyle
        return theme(for: style)
    }

    static func theme(for style: UIUserInterfaceStyle) -> ReplayTheme? {
        switch style {
        case .dark: return .dark
        case .light: return .light
        default: return nil
        }
    }

    private static func activeWindows() -> [UIWindow] {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
        let targetScenes = activeScenes.isEmpty ? scenes.filter { $0.activationState == .foregroundInactive } : activeScenes
        return targetScenes.flatMap(\.windows)
    }

    private static func captureView(_ view: UIView, in window: UIWindow, clipRect: CGRect,
                                    forcedRole: WireframeRole? = nil, context: CaptureContext,
                                    nextZIndex: inout Int, nextID: inout Int,
                                    claimedMarkers: inout Set<Int>) -> [WireframeNode] {
        guard !isInternalMarkerView(view), !view.isHidden, view.alpha > 0.01 else { return [] }
        if let tabBar = context.activeTabBar, shouldSkipInTabBar(view, rootTabBar: tabBar) {
            return []
        }

        let cgRect = view.convert(view.bounds, to: window)
        if cgRect.width <= 0 || cgRect.height <= 0 {
            guard !view.clipsToBounds, !view.subviews.isEmpty else { return [] }
            let buttonTitleLabel = (view as? UIButton).flatMap { buttonTitle($0) != nil ? $0.titleLabel : nil }
            var hoisted: [WireframeNode] = []
            for subview in view.subviews where subview !== buttonTitleLabel {
                hoisted.append(contentsOf: captureView(
                    subview,
                    in: window,
                    clipRect: clipRect,
                    context: context,
                    nextZIndex: &nextZIndex,
                    nextID: &nextID,
                    claimedMarkers: &claimedMarkers
                ))
            }
            return hoisted
        }
        guard cgRect.intersects(clipRect) else { return [] }

        let nodeID = nextID
        nextID += 1
        let zIndex = nextZIndex
        nextZIndex += 1
        let rect = WireframeRect(left: Double(cgRect.origin.x), top: Double(cgRect.origin.y),
                                 width: Double(cgRect.width), height: Double(cgRect.height))
        let rawIdentifier = view.accessibilityIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        let scrubbedIdentifier = rawIdentifier.map { TelemetryScrub.default.text($0) }
        let blockedByID = (rawIdentifier.map { context.blockedIdentifiers.contains($0) } ?? false)
            || (scrubbedIdentifier.map { context.blockedIdentifiers.contains($0) } ?? false)

        let info = classifyView(
            view,
            cgRect: cgRect,
            forcedRole: forcedRole,
            rawIdentifier: rawIdentifier,
            blockedByID: blockedByID,
            context: context
        )
        var children: [WireframeNode] = []
        if info.shouldRecurse {
            let childClip = view.clipsToBounds ? cgRect.intersection(clipRect) : clipRect
            var childContext = context
            if isBarBackground(view) {
                childContext.insideBarBackground = true
            }
            if let tabBar = view as? UITabBar {
                childContext.activeTabBar = tabBar
                childContext.activeTabLensRect = findTabSelectionRect(in: tabBar, window: window)
            } else if childContext.activeTabBar != nil {
                let className = String(describing: type(of: view))
                if className.contains("SelectedContentView") {
                    childContext.inSelectedTabContent = true
                } else if className.contains("ContentView") {
                    childContext.inSelectedTabContent = false
                }
            }

            if isHostingView(view) {
                children = captureHostingChildren(
                    of: view,
                    in: window,
                    clipRect: childClip,
                    context: childContext,
                    nextZIndex: &nextZIndex,
                    nextID: &nextID,
                    claimedMarkers: &claimedMarkers
                )
            } else {
                let buttonTitleLabel = (view as? UIButton).flatMap { buttonTitle($0) != nil ? $0.titleLabel : nil }
                for subview in view.subviews where subview !== buttonTitleLabel {
                    children.append(contentsOf: captureView(
                        subview,
                        in: window,
                        clipRect: childClip,
                        context: childContext,
                        nextZIndex: &nextZIndex,
                        nextID: &nextID,
                        claimedMarkers: &claimedMarkers
                    ))
                }
                if view is UITabBar {
                    deduplicateTabNodes(in: &children, activeLensRect: childContext.activeTabLensRect)
                }
            }
            if !info.blocked, (info.role == .tab || info.role == .button) {
                let childTextLabel = info.role == .tab ? children.first(where: { $0.role == .text })?.label : nil
                let propagatedIcon = info.icon ?? inferIconKey(
                    identifier: rawIdentifier,
                    label: view.accessibilityLabel ?? childTextLabel
                )
                if let propagatedIcon {
                    for idx in children.indices where children[idx].role == .icon && children[idx].icon == nil {
                        children[idx].icon = propagatedIcon
                    }
                }
            }
        }

        // Prune unstyled pure-layout containers with no semantic meaning and hoist their children directly.
        if !info.blocked, info.role == .container, info.style == nil,
           scrubbedIdentifier == nil, info.label == nil, info.maskedTextLength == 0,
           info.icon == nil, info.state.isEmpty {
            return children
        }

        return [
            WireframeNode(
                id: nodeID,
                role: info.role,
                rect: rect,
                zIndex: zIndex,
                identifier: scrubbedIdentifier,
                label: info.label,
                maskedTextLength: info.maskedTextLength,
                state: info.state,
                blocked: info.blocked,
                icon: info.blocked ? nil : info.icon,
                style: info.style,
                children: children
            ),
        ]
    }

    private static func classifyView(_ view: UIView, cgRect: CGRect, forcedRole: WireframeRole? = nil,
                                     rawIdentifier: String?, blockedByID: Bool,
                                     context: CaptureContext) -> Classification {
        var state = accessibilityState(for: view)
        let className = String(describing: type(of: view))

        if isActivityIndicator(view) || (view is UIImageView && isDescendantOfClass(matching: "ActivityIndicator", view: view)) {
            let style = extractStyle(for: view, role: .icon, blocked: false)
            return Classification(role: .icon, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: false)
        }
        if isBarBackground(view) || (view is UIImageView && (context.insideBarBackground || isDescendantOfClass(matching: "_UIBarBackground", view: view))) {
            let style = extractStyle(for: view, role: .container, blocked: false)
            return Classification(role: .container, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: !(view is UIImageView))
        }
        if view is UIImageView, rawIdentifier == nil, !blockedByID, cgRect.width <= 36, cgRect.height <= 36 {
            let style = extractStyle(for: view, role: .icon, blocked: false)
            let icon = inferIconKey(identifier: nil, label: view.accessibilityLabel)
            return Classification(role: .icon, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, icon: icon, style: style, shouldRecurse: false)
        }

        if let blockedMediaRole = blockedRole(for: view) {
            let style = extractStyle(for: view, role: blockedMediaRole, blocked: true)
            return Classification(role: blockedMediaRole, state: state, label: nil, maskedTextLength: 0,
                                  blocked: true, style: style, shouldRecurse: false)
        }
        if blockedByID {
            let style = extractStyle(for: view, role: .container, blocked: true)
            return Classification(role: .container, state: state, label: nil, maskedTextLength: 0,
                                  blocked: true, style: style, shouldRecurse: false)
        }
        if view is UITextField || view is UITextView {
            if let control = view as? UIControl, !control.isEnabled { state.insert(.disabled) }
            if view.isFirstResponder { state.insert(.focused) }
            let style = extractStyle(for: view, role: .input, blocked: false)
            return Classification(role: .input, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: false)
        }
        if let toggle = view as? UISwitch {
            if toggle.isOn { state.insert(.checked) }
            if !toggle.isEnabled { state.insert(.disabled) }
            let style = extractStyle(for: view, role: .switch, blocked: false)
            return Classification(role: .switch, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: false)
        }
        if isNavigationTitleControl(className: className) {
            let style = extractStyle(for: view, role: .container, blocked: false)
            return Classification(role: .container, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: true)
        }
        if let button = view as? UIButton {
            if !button.isEnabled { state.insert(.disabled) }
            if button.isSelected { state.insert(.selected) }
            let rawTitle = buttonTitle(button)
            let text = rawTitle.map { classifyText($0, safeLabels: context.safeLabels) }
            let style = extractStyle(for: view, role: .button, blocked: false)
            let icon = (rawTitle == nil && cgRect.width <= 64 && cgRect.height <= 56)
                ? inferIconKey(identifier: rawIdentifier, label: button.accessibilityLabel)
                : nil
            return Classification(role: .button, state: state, label: text?.label, maskedTextLength: text?.maskedLength ?? 0,
                                  blocked: false, icon: icon, style: style, shouldRecurse: true)
        }
        if let labelView = view as? UILabel {
            if !labelView.isEnabled { state.insert(.disabled) }
            let text = labelView.text.map { classifyText($0, safeLabels: context.safeLabels) }
            let style = extractStyle(for: view, role: .text, blocked: false)
            return Classification(role: .text, state: state, label: text?.label, maskedTextLength: text?.maskedLength ?? 0,
                                  blocked: false, style: style, shouldRecurse: false)
        }
        if isTabButton(className: className) {
            if let control = view as? UIControl {
                if !control.isEnabled { state.insert(.disabled) }
                if control.isSelected { state.insert(.selected) }
                if control.isFocused { state.insert(.focused) }
            }
            if let activeLensRect = context.activeTabLensRect,
               rectsApproximatelyEqual(cgRect, activeLensRect, tolerance: 8) {
                state.insert(.selected)
            } else if let tabBar = context.activeTabBar, tabItemMatchesSelectedTitle(view, tabBar: tabBar) {
                state.insert(.selected)
            }
            let style = extractStyle(for: view, role: .tab, blocked: false)
            return Classification(role: .tab, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: true)
        }
        if let control = view as? UIControl {
            if !control.isEnabled { state.insert(.disabled) }
            if control.isSelected { state.insert(.selected) }
            if control.isFocused { state.insert(.focused) }
            let role: WireframeRole = forcedRole ?? (view.accessibilityTraits.contains(.tabBar) ? .tab : .button)
            let style = extractStyle(for: view, role: role, blocked: false)
            return Classification(role: role, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: true)
        }
        let role: WireframeRole
        if let forcedRole {
            role = forcedRole
        } else if view is UITabBar {
            role = .tab
        } else if view is UIScrollView {
            role = .scroll
        } else if view.accessibilityTraits.contains(.button) {
            role = .button
        } else {
            role = .container
        }
        let style = extractStyle(for: view, role: role, blocked: false)
        return Classification(role: role, state: state, label: nil, maskedTextLength: 0,
                              blocked: false, style: style, shouldRecurse: true)
    }

    private static func extractStyle(for view: UIView, role: WireframeRole, blocked: Bool) -> WireframeStyle? {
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
            style.backgroundColor = viewBackground ?? buttonBackground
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

    private static func cssColor(_ color: UIColor?, traitCollection: UITraitCollection) -> String? {
        guard let color else { return nil }
        return cssColor(color.resolvedColor(with: traitCollection).cgColor)
    }

    private static func cssColor(_ cgColor: CGColor?) -> String? {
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

    private static func cssFontWeight(for font: UIFont) -> Int? {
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

    private static func cssTextAlign(_ alignment: NSTextAlignment, for view: UIView) -> String? {
        switch alignment {
        case .left: "left"
        case .center: "center"
        case .right: "right"
        case .justified: "justify"
        case .natural: view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? "right" : "left"
        @unknown default: nil
        }
    }

    private static func isInternalMarkerView(_ view: UIView) -> Bool {
        if view is TapMarkerView { return true }
        #if canImport(SwiftUI)
        if view is ReplayMarkerView { return true }
        #endif
        return false
    }

    private static func classifyText(_ rawText: String, safeLabels: Set<String>) -> (label: String?, maskedLength: Int) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, 0) }
        if safeLabels.contains(rawText) { return (rawText, 0) }
        let normalized = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !normalized.isEmpty, safeLabels.contains(normalized) { return (normalized, 0) }
        return (nil, WireframeNode.bucketLength(rawText.count))
    }

    private static func blockedRole(for view: UIView) -> WireframeRole? {
        if view is UIImageView { return .image }
        if isInstance(view, ofClassNamed: "WKWebView") { return .webview }
        if isInstance(view, ofClassNamed: "MTKView") { return .video }
        if isBlockedLayer(view.layer) || containsNonViewBlockedLayer(view.layer, depth: 0) { return .video }
        return nil
    }

    private static func containsNonViewBlockedLayer(_ layer: CALayer, depth: Int) -> Bool {
        guard depth < 4, let sublayers = layer.sublayers else { return false }
        for sublayer in sublayers where !(sublayer.delegate is UIView) {
            if isBlockedLayer(sublayer) || containsNonViewBlockedLayer(sublayer, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    private static func isBlockedLayer(_ layer: CALayer) -> Bool {
        layer is CAMetalLayer
            || isInstance(layer, ofClassNamed: "AVPlayerLayer")
            || isInstance(layer, ofClassNamed: "AVSampleBufferDisplayLayer")
    }

    private static func isInstance(_ object: AnyObject, ofClassNamed className: String) -> Bool {
        guard let target = NSClassFromString(className) else { return false }
        return object.isKind(of: target)
    }

    private static func accessibilityState(for view: UIView) -> Set<NodeState> {
        var state: Set<NodeState> = []
        let traits = view.accessibilityTraits
        if traits.contains(.notEnabled) { state.insert(.disabled) }
        if traits.contains(.selected) { state.insert(.selected) }
        if view.isFocused { state.insert(.focused) }
        return state
    }

    private static func buttonTitle(_ button: UIButton) -> String? {
        if let title = button.currentTitle, !title.isEmpty { return title }
        if let configTitle = button.configuration?.title, !configTitle.isEmpty { return configTitle }
        return nil
    }

    private static func isHostingView(_ view: UIView) -> Bool {
        let name = String(describing: type(of: view))
        return name.contains("HostingView") || name.contains("BarItemHost")
    }

    private static func isBarBackground(_ view: UIView) -> Bool {
        String(describing: type(of: view)).contains("_UIBarBackground")
    }

    private static func isActivityIndicator(_ view: UIView) -> Bool {
        view is UIActivityIndicatorView || String(describing: type(of: view)).contains("ActivityIndicator")
    }

    private static func isNavigationTitleControl(className: String) -> Bool {
        className.contains("NavigationBarTitle") || className.contains("NavigationBarLargeTitle")
    }

    private static func isTabButton(className: String) -> Bool {
        className.contains("TabButton") || className.contains("TabBarButton")
    }

    private static func rectsApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    private static func isDescendantOfClass(matching substring: String, view: UIView) -> Bool {
        var current = view.superview
        while let parent = current {
            if String(describing: type(of: parent)).contains(substring) { return true }
            current = parent.superview
        }
        return false
    }

    private static func shouldSkipInTabBar(_ view: UIView, rootTabBar: UITabBar) -> Bool {
        guard view !== rootTabBar else { return false }
        let className = String(describing: type(of: view))
        let internalTokens = ["Glass", "Lens", "Mask", "Backdrop", "DestOut", "Portal", "SDF"]
        if internalTokens.contains(where: { className.contains($0) }) { return true }
        if className.contains("Platter"), !hasTabControlDescendant(view) { return true }
        if !(view is UILabel), !(view is UIControl), isOpaqueDarkOverlay(view) { return true }
        return false
    }

    private static func hasTabControlDescendant(_ view: UIView) -> Bool {
        for subview in view.subviews {
            if subview is UIControl || isTabButton(className: String(describing: type(of: subview))) {
                return true
            }
            if hasTabControlDescendant(subview) { return true }
        }
        return false
    }

    private static func isOpaqueDarkOverlay(_ view: UIView) -> Bool {
        let color = view.backgroundColor?.resolvedColor(with: view.traitCollection).cgColor
            ?? view.layer.backgroundColor
        guard let cgColor = color, let components = srgbComponents(of: cgColor) else { return false }
        return components.alpha >= 0.85 && components.r <= 0.08 && components.g <= 0.08 && components.b <= 0.08
    }

    private static func findTabSelectionRect(in tabBar: UITabBar, window: UIWindow) -> CGRect? {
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

    private static func tabItemMatchesSelectedTitle(_ view: UIView, tabBar: UITabBar) -> Bool {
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

    private static func deduplicateTabNodes(in nodes: inout [WireframeNode], activeLensRect: CGRect?) {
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

    // MARK: - SwiftUI Hosting View Extraction (CALayer + Accessibility + Marker Merge)

    private static func captureHostingChildren(of view: UIView, in window: UIWindow, clipRect: CGRect,
                                               context: CaptureContext, nextZIndex: inout Int,
                                               nextID: inout Int, claimedMarkers: inout Set<Int>) -> [WireframeNode] {
        var entries: [WireframeNode] = []
        var visitedSubviews: Set<ObjectIdentifier> = []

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

        for subview in view.subviews {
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

    private static func walkHostingSublayers(of layer: CALayer, hostingView: UIView, in window: UIWindow,
                                             clipRect: CGRect, context: CaptureContext,
                                             visitedSubviews: inout Set<ObjectIdentifier>,
                                             entries: inout [WireframeNode], nextZIndex: inout Int,
                                             nextID: inout Int, claimedMarkers: inout Set<Int>) {
        guard let sublayers = layer.sublayers else { return }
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

            let layerClass = String(describing: type(of: sublayer))
            let wireRect = WireframeRect(
                left: Double(cgRect.origin.x),
                top: Double(cgRect.origin.y),
                width: Double(cgRect.width),
                height: Double(cgRect.height)
            )

            if isBlockedLayer(sublayer) {
                let id = nextID; nextID += 1
                let z = nextZIndex; nextZIndex += 1
                entries.append(WireframeNode(
                    id: id,
                    role: .video,
                    rect: wireRect,
                    zIndex: z,
                    blocked: true,
                    style: extractLayerStyle(sublayer)
                ))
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

            if layerClass.contains("ImageLayer") {
                let id = nextID; nextID += 1
                let z = nextZIndex; nextZIndex += 1
                let isSmallIcon = cgRect.width <= 36 && cgRect.height <= 36
                entries.append(WireframeNode(
                    id: id,
                    role: isSmallIcon ? .icon : .image,
                    rect: wireRect,
                    zIndex: z,
                    blocked: !isSmallIcon,
                    style: extractLayerStyle(sublayer)
                ))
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

            if layerClass.contains("ColorShapeLayer") {
                if cgRect.width <= 36 && cgRect.height <= 36 {
                    let id = nextID; nextID += 1
                    let z = nextZIndex; nextZIndex += 1
                    entries.append(WireframeNode(
                        id: id,
                        role: .icon,
                        rect: wireRect,
                        zIndex: z,
                        blocked: false,
                        style: extractLayerStyle(sublayer)
                    ))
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
            }

            if layerClass.contains("CGDrawingLayer") {
                let id = nextID; nextID += 1
                let z = nextZIndex; nextZIndex += 1
                if cgRect.width <= 22 && cgRect.height <= 24 {
                    entries.append(WireframeNode(
                        id: id,
                        role: .icon,
                        rect: wireRect,
                        zIndex: z,
                        blocked: false,
                        style: extractLayerStyle(sublayer)
                    ))
                } else {
                    let estimatedLines = max(1.0, floor(cgRect.height / 20.0))
                    let approxChars = max(4, Int((cgRect.width / 8.0) * estimatedLines))
                    let bucket = WireframeNode.bucketLength(approxChars)
                    var style = extractLayerStyle(sublayer) ?? WireframeStyle()
                    if isOverDarkBackground(wireRect, priorNodes: entries) {
                        style.textColor = "#ffffff"
                    }
                    entries.append(WireframeNode(
                        id: id,
                        role: .text,
                        rect: wireRect,
                        zIndex: z,
                        maskedTextLength: bucket,
                        blocked: false,
                        style: style.isEmpty ? nil : style
                    ))
                }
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

    private static func visitEmbeddedDelegateViews(in layer: CALayer, hostingView: UIView, in window: UIWindow,
                                                   clipRect: CGRect, context: CaptureContext,
                                                   visitedSubviews: inout Set<ObjectIdentifier>,
                                                   entries: inout [WireframeNode], nextZIndex: inout Int,
                                                   nextID: inout Int, claimedMarkers: inout Set<Int>) {
        guard let sublayers = layer.sublayers else { return }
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

    private static func visitHostingDelegateView(_ subview: UIView, hostingView: UIView, in window: UIWindow,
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

    private static func extractLayerStyle(_ layer: CALayer) -> WireframeStyle? {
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

    private static func isOverDarkBackground(_ rect: WireframeRect, priorNodes: [WireframeNode]) -> Bool {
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

    private static func perceivedLuminance(cssColor: String) -> Double? {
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

    private static func srgbComponents(of cgColor: CGColor) -> (r: CGFloat, g: CGFloat, b: CGFloat, alpha: CGFloat)? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = cgColor.colorSpace?.name == srgb.name
                ? cgColor
                : cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
              let components = converted.components, components.count >= 3 else {
            return nil
        }
        return (components[0], components[1], components[2], converted.alpha)
    }

    private static func collectAccessibilityElements(from root: NSObject) -> [NSObject] {
        var result: [NSObject] = []
        var visited: Set<ObjectIdentifier> = []

        func walk(_ container: NSObject, depth: Int) {
            guard depth < 32 else { return }
            let objID = ObjectIdentifier(container)
            guard !visited.contains(objID) else { return }
            visited.insert(objID)

            var children: [Any] = []
            if let direct = container.accessibilityElements, !direct.isEmpty {
                children = direct
            } else {
                let count = container.accessibilityElementCount()
                if count != NSNotFound, count > 0 {
                    children.reserveCapacity(count)
                    for index in 0..<count {
                        if let item = container.accessibilityElement(at: index) {
                            children.append(item)
                        }
                    }
                }
            }

            for child in children {
                guard let childObj = child as? NSObject else { continue }
                if childObj is UIView { continue }
                if childObj.accessibilityElementsHidden { continue }
                if childObj.isAccessibilityElement {
                    result.append(childObj)
                } else {
                    walk(childObj, depth: depth + 1)
                }
            }
        }

        walk(root, depth: 0)
        return result
    }

    private static func mergeAccessibilityElements(_ elements: [NSObject], in window: UIWindow, clipRect: CGRect,
                                                   context: CaptureContext, into entries: inout [WireframeNode],
                                                   nextZIndex: inout Int, nextID: inout Int) {
        let screenSpace = window.windowScene?.screen.coordinateSpace
        for element in elements {
            let screenFrame = element.accessibilityFrame
            let cgRect: CGRect
            if let screenSpace {
                cgRect = screenSpace.convert(screenFrame, to: window)
            } else {
                cgRect = CGRect(
                    x: screenFrame.origin.x - window.frame.origin.x,
                    y: screenFrame.origin.y - window.frame.origin.y,
                    width: screenFrame.width,
                    height: screenFrame.height
                )
            }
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
            let traits = element.accessibilityTraits
            var state: Set<NodeState> = []
            if traits.contains(.notEnabled) { state.insert(.disabled) }
            if traits.contains(.selected) { state.insert(.selected) }

            let rawIdentifier = (element as? UIAccessibilityIdentification)?.accessibilityIdentifier.flatMap { $0.isEmpty ? nil : $0 }
            let scrubbedIdentifier = rawIdentifier.map { TelemetryScrub.default.text($0) }
            let blockedByID = (rawIdentifier.map { context.blockedIdentifiers.contains($0) } ?? false)
                || (scrubbedIdentifier.map { context.blockedIdentifiers.contains($0) } ?? false)
            let rawLabel = element.accessibilityLabel.flatMap { $0.isEmpty ? nil : $0 }
            let textResult = rawLabel.map { classifyText($0, safeLabels: context.safeLabels) }

            let role: WireframeRole
            if blockedByID {
                role = .container
            } else if traits.contains(.button) || traits.contains(.link) {
                role = .button
            } else if traits.contains(.image) {
                role = (rawIdentifier == nil && cgRect.width <= 36 && cgRect.height <= 36) ? .icon : .image
            } else if traits.contains(.staticText) || traits.contains(.header) || textResult != nil {
                role = .text
            } else {
                role = .container
            }

            let isHeading = traits.contains(.header)
            let blocked = blockedByID || role == .image
            let inferredIcon = (!blocked && (rawIdentifier?.hasPrefix("monitor-camera-") != true))
                ? inferIconKey(identifier: rawIdentifier, label: rawLabel)
                : nil

            // Avoid duplicating UIKit controls (like UISwitch wrappers) or already-extracted controls/layers at the same rect.
            if let existingIndex = findMatchingEntryIndex(for: wireRect, role: role, in: entries) {
                if entries[existingIndex].identifier == nil, let scrubbedIdentifier {
                    entries[existingIndex].identifier = scrubbedIdentifier
                }
                entries[existingIndex].state.formUnion(state)
                if isHeading {
                    var updatedStyle = entries[existingIndex].style ?? WireframeStyle()
                    updatedStyle.isHeading = true
                    entries[existingIndex].style = updatedStyle
                }
                if blocked {
                    entries[existingIndex].blocked = true
                    entries[existingIndex].label = nil
                    entries[existingIndex].maskedTextLength = 0
                    entries[existingIndex].icon = nil
                } else {
                    if let inferredIcon {
                        if entries[existingIndex].role == .icon, entries[existingIndex].icon == nil {
                            entries[existingIndex].icon = inferredIcon
                        } else {
                            let enclosedIcons = entries.indices.filter { idx in
                                entries[idx].role == .icon && wireRect.contains(entries[idx].rect, tolerance: 4)
                            }
                            if enclosedIcons.count == 1, entries[enclosedIcons[0]].icon == nil {
                                entries[enclosedIcons[0]].icon = inferredIcon
                            } else if entries[existingIndex].role == .button, wireRect.width <= 64, wireRect.height <= 56,
                                      entries[existingIndex].icon == nil {
                                entries[existingIndex].icon = inferredIcon
                            }
                        }
                    }
                    if entries[existingIndex].role == .text {
                        if let textResult {
                            entries[existingIndex].label = textResult.label
                            entries[existingIndex].maskedTextLength = textResult.maskedLength
                        }
                    } else if entries[existingIndex].role == .container, role == .button {
                        entries[existingIndex].role = .button
                        let hasChildText = entries.enumerated().contains { idx, other in
                            idx != existingIndex && other.role == .text && wireRect.contains(other.rect, tolerance: 4)
                        }
                        if !hasChildText, let textResult {
                            entries[existingIndex].label = textResult.label
                            entries[existingIndex].maskedTextLength = textResult.maskedLength
                        }
                    }
                }
                continue
            }

            if !blocked, let inferredIcon {
                let enclosedIcons = entries.indices.filter { idx in
                    entries[idx].role == .icon && wireRect.contains(entries[idx].rect, tolerance: 4)
                }
                if enclosedIcons.count == 1, entries[enclosedIcons[0]].icon == nil {
                    entries[enclosedIcons[0]].icon = inferredIcon
                }
            }

            // If this AX node encloses an already-captured .switch (a SwiftUI Toggle row wrapper),
            // do not draw a full-row .button box over the switch and row text.
            if let switchIdx = entries.firstIndex(where: { $0.role == .switch && wireRect.contains($0.rect, tolerance: 6) }) {
                if entries[switchIdx].identifier == nil, let scrubbedIdentifier {
                    entries[switchIdx].identifier = scrubbedIdentifier
                }
                continue
            }

            var style = WireframeStyle()
            style.isHeading = isHeading
            if isOverDarkBackground(wireRect, priorNodes: entries) {
                style.textColor = "#ffffff"
            }

            let nodeIcon: String? = if !blocked && (role == .icon || (role == .button && wireRect.width <= 64 && wireRect.height <= 56 && textResult == nil)) {
                inferredIcon
            } else {
                nil
            }

            let id = nextID; nextID += 1
            let z = nextZIndex; nextZIndex += 1
            entries.append(WireframeNode(
                id: id,
                role: role,
                rect: wireRect,
                zIndex: z,
                identifier: scrubbedIdentifier,
                label: blocked ? nil : textResult?.label,
                maskedTextLength: blocked ? 0 : (textResult?.maskedLength ?? 0),
                state: state,
                blocked: blocked,
                icon: nodeIcon,
                style: style.isEmpty ? nil : style
            ))
        }
    }

    /// Maps fixed UI identifiers or short static labels to the closed allowlist of wireframe icon keys.
    /// Never echoes raw inputs back to callers.
    static func inferIconKey(identifier: String?, label: String?) -> String? {
        if let identifier, let matched = inferIconKey(from: identifier, maxWords: 12) {
            return matched
        }
        if let label, let matched = inferIconKey(from: label, maxWords: 5) {
            return matched
        }
        return nil
    }

    private static let allowedIconKeys: Set<String> = [
        "back", "close", "add", "profile", "settings", "camera", "monitor",
        "delete", "people", "info", "lock", "bell", "check", "chevron-right",
        "menu", "wifi", "sparkles",
    ]

    private static func inferIconKey(from raw: String, maxWords: Int) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("@"), !trimmed.contains("://") else { return nil }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count <= maxWords else { return nil }

        let lower = trimmed.lowercased()
        if allowedIconKeys.contains(lower) {
            return lower
        }

        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !tokens.isEmpty else { return nil }
        let tokenSet = Set(tokens)

        if lower == "chevron.right" || lower.contains("chevron-right")
            || (tokenSet.contains("chevron") && tokenSet.contains("right"))
            || tokenSet.contains("forward") {
            return "chevron-right"
        }
        if tokenSet.contains("back") || tokenSet.contains("previous")
            || (tokenSet.contains("chevron") && (tokenSet.contains("left") || tokenSet.contains("backward"))) {
            return "back"
        }
        if tokenSet.contains("close") || tokenSet.contains("dismiss") || tokenSet.contains("xmark") {
            return "close"
        }
        if tokenSet.contains("wifi") || (tokenSet.contains("wi") && tokenSet.contains("fi")) {
            return "wifi"
        }
        if tokenSet.contains("sparkles") || tokenSet.contains("upgrade") || tokenSet.contains("premium") {
            return "sparkles"
        }
        if tokenSet.contains("delete") || tokenSet.contains("remove") || tokenSet.contains("trash") {
            return "delete"
        }
        if tokenSet.contains("people") || tokenSet.contains("family") || tokenSet.contains("invite")
            || tokenSet.contains("members") || lower.contains("person.2") {
            return "people"
        }
        if tokenSet.contains("profile") || tokenSet.contains("avatar") || tokenSet.contains("account")
            || tokenSet.contains("person") {
            return "profile"
        }
        if tokenSet.contains("lock") || tokenSet.contains("privacy") || tokenSet.contains("security") {
            return "lock"
        }
        if tokenSet.contains("bell") || tokenSet.contains("alert") || tokenSet.contains("alerts")
            || tokenSet.contains("alerting") || tokenSet.contains("notification") || tokenSet.contains("notifications") {
            return "bell"
        }
        if tokenSet.contains("settings") || tokenSet.contains("gear") || tokenSet.contains("gearshape") {
            return "settings"
        }
        if tokenSet.contains("info") || tokenSet.contains("information") || tokenSet.contains("help")
            || tokenSet.contains("questionmark") || (tokenSet.contains("how") && tokenSet.contains("works")) {
            return "info"
        }
        if tokenSet.contains("check") || tokenSet.contains("checkmark") {
            return "check"
        }
        if tokenSet.contains("menu") || tokenSet.contains("more") || tokenSet.contains("ellipsis") {
            return "menu"
        }
        if tokenSet.contains("monitor") || tokenSet.contains("play") {
            return "monitor"
        }
        if tokenSet.contains("camera") || tokenSet.contains("cameras") || tokenSet.contains("video") {
            return "camera"
        }
        if tokenSet.contains("add") || tokenSet.contains("plus") {
            return "add"
        }
        return nil
    }

    private static func findMatchingEntryIndex(for rect: WireframeRect, role: WireframeRole,
                                               in entries: [WireframeNode]) -> Int? {
        for (index, node) in entries.enumerated() {
            let tolerance: Double = (node.role == .switch || role == .text || node.role == .text) ? 6 : 4
            if node.rect.approximatelyEquals(rect, tolerance: tolerance) {
                return index
            }
            if node.role == .switch, rect.approximatelyEquals(node.rect, tolerance: 12) {
                return index
            }
        }
        return nil
    }

    private static func maxZIndex(in nodes: [WireframeNode]) -> Int {
        var highest = Int.min
        for node in nodes {
            if node.zIndex > highest { highest = node.zIndex }
            let childMax = maxZIndex(in: node.children)
            if childMax > highest { highest = childMax }
        }
        return highest
    }

    private static func rootRole(for window: UIWindow) -> WireframeRole {
        if window.windowLevel > .normal { return .dialog }
        var controller = window.rootViewController
        while let current = controller {
            if current is UIAlertController { return .dialog }
            if current.presentingViewController != nil { return .sheet }
            controller = current.presentedViewController
        }
        return .container
    }
}

/// Coordinates event-driven, throttled wireframe capture with zero idle timers.
@MainActor
enum ReplayCaptureCoordinator {
    private static var enabled = false
    private static var throttler = ReplayCaptureThrottler()
    private static var scheduledTask: Task<Void, Never>?

    static func install() {
        guard !enabled else { return }
        enabled = true
        TelemetryReplay.setReadyObserver {
            Task { @MainActor in
                ReplayCaptureCoordinator.scheduleCapture()
            }
        }
        scheduleCapture()
    }

    static func handleTouchEnded(at point: CGPoint) {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else { return }
        client.recordTouch(x: Double(point.x), y: Double(point.y))
        scheduleCapture()
    }

    static func scheduleCapture() {
        guard enabled, let client = TelemetryReplay.client, client.canRecord else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let action = throttler.requestCapture(now: now, interval: client.configuration.captureInterval)
        switch action {
        case .ignore:
            return
        case .nextTurn:
            scheduledTask = Task { @MainActor in
                await Task.yield()
                performCapture()
            }
        case .afterDelay(let delay):
            scheduledTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                performCapture()
            }
        }
    }

    static func reset() {
        scheduledTask?.cancel()
        scheduledTask = nil
        throttler.cancelPending()
        enabled = false
        TelemetryReplay.setReadyObserver(nil)
    }

    private static func performCapture() {
        scheduledTask = nil
        guard enabled, let client = TelemetryReplay.client, client.canRecord else {
            throttler.cancelPending()
            return
        }
        throttler.didCapture(at: ProcessInfo.processInfo.systemUptime)
        if let snapshot = WireframeCapture.capture(
            safeLabels: client.configuration.safeLabels,
            blockedIdentifiers: client.configuration.blockedIdentifiers
        ) {
            client.recordSnapshot(snapshot)
        }
    }
}
#endif
