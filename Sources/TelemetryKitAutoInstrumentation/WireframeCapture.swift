#if canImport(UIKit) && !os(watchOS)
import Foundation
import QuartzCore
import TelemetryKit
import UIKit

/// Generic UIKit window/view walker producing a privacy-safe `WireframeSnapshot` on `@MainActor`.
@MainActor
public enum WireframeCapture {
    struct Classification {
        var role: WireframeRole
        var state: Set<NodeState>
        var label: String?
        var maskedTextLength: Int
        var textUnmasked: Bool = false
        var blocked: Bool
        var icon: String? = nil
        var style: WireframeStyle?
        var shouldRecurse: Bool
    }

    struct CaptureContext {
        var safeLabels: Set<String>
        var blockedIdentifiers: Set<String>
        /// `ReplayConfiguration.unmaskedIdentifiers`: text under a matching identifier skips the safe-labels check.
        var unmaskedIdentifiers: ElementIds = .none
        /// True below a UIKit view whose identifier matched `unmaskedIdentifiers`.
        var unmasked: Bool = false
        /// Window-space frames of SwiftUI markers and accessibility elements whose identifier matched.
        var unmaskRects: [CGRect] = []
        var insideBarBackground: Bool = false
        var activeTabBar: UITabBar?
        var activeTabLensRect: CGRect?
        var inSelectedTabContent: Bool = false

        /// True when text drawn in `rect` is covered by an unmasked identifier (never for text input: callers skip those).
        func isTextUnmasked(in rect: CGRect) -> Bool {
            if unmasked { return true }
            return unmaskRects.contains { $0.insetBy(dx: -2, dy: -2).contains(rect) }
        }
    }

    /// Captures all visible windows of the active foreground `UIWindowScene`.
    public static func capture(safeLabels: Set<String> = [], blockedIdentifiers: Set<String> = [],
                               unmaskedIdentifiers: ElementIds = .none, screenName: String? = nil) -> WireframeSnapshot? {
        let windows = activeWindows()
        guard !windows.isEmpty else { return nil }
        let timestampMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        return capture(windows: windows, safeLabels: safeLabels, blockedIdentifiers: blockedIdentifiers,
                       unmaskedIdentifiers: unmaskedIdentifiers, screenName: screenName, timestampMs: timestampMs)
    }

    /// Captures a snapshot from an explicit list of windows (testable without an active scene).
    static func capture(windows: [UIWindow], safeLabels: Set<String> = [], blockedIdentifiers: Set<String> = [],
                        unmaskedIdentifiers: ElementIds = .none, screenName: String? = nil, timestampMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())) -> WireframeSnapshot? {
        let visible = windows
            .filter { !$0.isHidden && $0.alpha > 0.01 && !$0.bounds.isEmpty }
            // The keyboard's own windows span the whole screen: as a dialog they hid everything while someone typed
            .filter { !TapObserver.isKeyboard(windowClass: NSStringFromClass(type(of: $0))) }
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
            let context = CaptureContext(safeLabels: safeLabels, blockedIdentifiers: blockedIdentifiers,
                                         unmaskedIdentifiers: unmaskedIdentifiers)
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

    static func activeWindows() -> [UIWindow] {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
        let targetScenes = activeScenes.isEmpty ? scenes.filter { $0.activationState == .foregroundInactive } : activeScenes
        return targetScenes.flatMap(\.windows)
    }

    static func captureView(_ view: UIView, in window: UIWindow, clipRect: CGRect,
                            forcedRole: WireframeRole? = nil, context: CaptureContext,
                            nextZIndex: inout Int, nextID: inout Int,
                            claimedMarkers: inout Set<Int>) -> [WireframeNode] {
        guard !view.isHidden, view.alpha > 0.01 else { return [] }
        if isInternalMarkerView(view) {
            return occluderNodes(for: view, in: window, clipRect: clipRect, nextZIndex: &nextZIndex, nextID: &nextID)
        }
        if let tabBar = context.activeTabBar, shouldSkipInTabBar(view, rootTabBar: tabBar) {
            return []
        }

        var cgRect = view.convert(view.bounds, to: window)
        if let control = view as? UIRefreshControl {
            guard isPulled(control) else { return [] }
            let side = min(refreshRingSide, cgRect.width, cgRect.height)
            cgRect = CGRect(x: cgRect.midX - side / 2, y: cgRect.midY - side / 2, width: side, height: side)
        }
        if cgRect.width <= 0 || cgRect.height <= 0 {
            guard !view.clipsToBounds, !view.subviews.isEmpty else { return [] }
            let buttonTitleLabel = (view as? UIButton).flatMap { buttonTitle($0) != nil ? $0.titleLabel : nil }
            var hoisted: [WireframeNode] = []
            for subview in drawOrdered(view.subviews) where subview !== buttonTitleLabel {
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

        var viewContext = context
        if !blockedByID, context.unmaskedIdentifiers.matches(scrubbedIdentifier) { viewContext.unmasked = true }

        var info = applyOcclusion(to: view, classification: classifyView(
            view,
            cgRect: cgRect,
            forcedRole: forcedRole,
            rawIdentifier: rawIdentifier,
            blockedByID: blockedByID,
            context: viewContext
        ))
        if !info.blocked, let stated = view.replayIconKey { info.icon = stated }
        var children: [WireframeNode] = []
        if info.shouldRecurse {
            let childClip = view.clipsToBounds ? cgRect.intersection(clipRect) : clipRect
            var childContext = viewContext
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
                for subview in drawOrdered(view.subviews) where subview !== buttonTitleLabel {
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
                textUnmasked: info.textUnmasked && !info.blocked,
                state: info.state,
                blocked: info.blocked,
                icon: info.blocked ? nil : info.icon,
                style: info.style,
                children: children
            ),
        ]
    }

    private static let refreshRingSide: CGFloat = 28

    /// A list keeps its refresh control behind its content until it is pulled down
    private static func isPulled(_ control: UIRefreshControl) -> Bool {
        guard !control.isRefreshing, let list = control.superview as? UIScrollView else { return true }
        return list.contentOffset.y + list.adjustedContentInset.top < -4
    }

    static func classifyView(_ view: UIView, cgRect: CGRect, forcedRole: WireframeRole? = nil,
                             rawIdentifier: String?, blockedByID: Bool,
                             context: CaptureContext) -> Classification {
        let state = accessibilityState(for: view)
        if let special = classifySpecialView(view, state: state, cgRect: cgRect, rawIdentifier: rawIdentifier,
                                             blockedByID: blockedByID, context: context) {
            return special
        }
        if let input = classifyInputOrText(view, state: state, cgRect: cgRect, rawIdentifier: rawIdentifier, context: context) {
            return input
        }
        if let control = classifyControlView(view, state: state, cgRect: cgRect, forcedRole: forcedRole, context: context) {
            return control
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

    /// Activity indicators, bar backgrounds, small icons and blocked views.
    private static func classifySpecialView(_ view: UIView, state: Set<NodeState>, cgRect: CGRect, rawIdentifier: String?,
                                            blockedByID: Bool, context: CaptureContext) -> Classification? {
        if let control = view as? UIRefreshControl {
            // it turns while the app loads; before that it shows how far it is pulled
            return Classification(role: .icon, state: state, label: nil, maskedTextLength: 0, blocked: false,
                                  icon: control.isRefreshing ? spinnerIconKey : ringIconKey, style: nil, shouldRecurse: false)
        }
        if isActivityIndicator(view) || (view is UIImageView && isDescendantOfClass(matching: "ActivityIndicator", view: view)) {
            // a spinner is drawn as the player's animated indicator at the view's size: no fill, border or corner box
            var style = extractStyle(for: view, role: .icon, blocked: false) ?? WireframeStyle()
            style.backgroundColor = nil
            style.cornerRadius = nil
            style.borderWidth = nil
            style.borderColor = nil
            return Classification(role: .icon, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, icon: spinnerIconKey, style: style.isEmpty ? nil : style, shouldRecurse: false)
        }
        if isBarBackground(view) || (view is UIImageView && (context.insideBarBackground || isDescendantOfClass(matching: "_UIBarBackground", view: view))) {
            let style = extractStyle(for: view, role: .container, blocked: false)
            return Classification(role: .container, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: !(view is UIImageView))
        }
        if let imageView = view as? UIImageView, !blockedByID, isSymbolLike(imageView, cgRect: cgRect) {
            let style = extractStyle(for: view, role: .icon, blocked: false)
            let icon = view.replayIconKey ?? inferIconKey(identifier: rawIdentifier, label: view.accessibilityLabel)
            return Classification(role: .icon, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, icon: icon, style: style, shouldRecurse: false)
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
        return nil
    }

    /// Text inputs, switches, navigation title controls, buttons and labels.
    private static func classifyInputOrText(_ view: UIView, state initialState: Set<NodeState>, cgRect: CGRect,
                                            rawIdentifier: String?, context: CaptureContext) -> Classification? {
        var state = initialState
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
        if isNavigationTitleControl(className: String(describing: type(of: view))) {
            let style = extractStyle(for: view, role: .container, blocked: false)
            return Classification(role: .container, state: state, label: nil, maskedTextLength: 0,
                                  blocked: false, style: style, shouldRecurse: true)
        }
        if let button = view as? UIButton {
            if !button.isEnabled { state.insert(.disabled) }
            if button.isSelected { state.insert(.selected) }
            let rawTitle = buttonTitle(button)
            let text = rawTitle.map { classifyText($0, safeLabels: context.safeLabels, unmasked: context.isTextUnmasked(in: cgRect)) }
            let style = extractStyle(for: view, role: .button, blocked: false)
            let icon = (rawTitle == nil && cgRect.width <= 64 && cgRect.height <= 56)
                ? inferIconKey(identifier: rawIdentifier, label: button.accessibilityLabel)
                : nil
            return Classification(role: .button, state: state, label: text?.label, maskedTextLength: text?.maskedLength ?? 0,
                                  textUnmasked: text?.unmasked ?? false, blocked: false, icon: icon, style: style, shouldRecurse: true)
        }
        if let labelView = view as? UILabel {
            if !labelView.isEnabled { state.insert(.disabled) }
            let text = labelView.text.map { classifyText($0, safeLabels: context.safeLabels, unmasked: context.isTextUnmasked(in: cgRect)) }
            let style = extractStyle(for: view, role: .text, blocked: false)
            return Classification(role: .text, state: state, label: text?.label, maskedTextLength: text?.maskedLength ?? 0,
                                  textUnmasked: text?.unmasked ?? false, blocked: false, style: style, shouldRecurse: false)
        }
        return nil
    }

    /// Tab buttons and other controls.
    private static func classifyControlView(_ view: UIView, state initialState: Set<NodeState>, cgRect: CGRect,
                                            forcedRole: WireframeRole?, context: CaptureContext) -> Classification? {
        var state = initialState
        if isTabButton(className: String(describing: type(of: view))) {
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
        return nil
    }

}
#endif
