#if canImport(UIKit) && !os(watchOS)
import Foundation
import QuartzCore
import TelemetryKit
import UIKit

/// Accessibility element collection and merge, icon inference and root role.
@MainActor
extension WireframeCapture {
    static func collectAccessibilityElements(from root: NSObject) -> [NSObject] {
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

    /// What an accessibility element contributes to the wireframe, before it is matched against the nodes already captured.
    struct AccessibilityCandidate {
        var rect: WireframeRect
        var role: WireframeRole
        var state: Set<NodeState>
        var scrubbedIdentifier: String?
        var isHeading: Bool
        var blocked: Bool
        var inferredIcon: String?
        var text: (label: String?, maskedLength: Int, unmasked: Bool)?
    }

    /// A text field, text editor, secure or search field as accessibility reports it: its text is never unmasked.
    static func isTextEntryElement(_ element: NSObject) -> Bool {
        if element.accessibilityTraits.contains(.searchField) || element.accessibilityTraits.contains(.keyboardKey) { return true }
        let className = String(describing: type(of: element))
        return ["TextField", "TextEditor", "TextView", "TextInput", "SearchField", "SecureField"].contains { className.contains($0) }
    }

    static func mergeAccessibilityElements(_ elements: [NSObject], in window: UIWindow, clipRect: CGRect,
                                           context: CaptureContext, into entries: inout [WireframeNode],
                                           nextZIndex: inout Int, nextID: inout Int) {
        // elements whose own identifier is unmasked cover the text of their frame (a row's identifier covers its Text)
        var context = context
        if context.unmaskedIdentifiers != .none {
            for element in elements where !isTextEntryElement(element) {
                guard let raw = (element as? UIAccessibilityIdentification)?.accessibilityIdentifier, !raw.isEmpty,
                      !context.blockedIdentifiers.contains(raw), !context.blockedIdentifiers.contains(TelemetryScrub.default.text(raw)),
                      context.unmaskedIdentifiers.matches(TelemetryScrub.default.text(raw)) else { continue }
                let rect = accessibilityRect(of: element, in: window)
                if !rect.isNull, !rect.isEmpty, rect.width.isFinite, rect.height.isFinite { context.unmaskRects.append(rect) }
            }
        }
        for element in elements {
            let cgRect = accessibilityRect(of: element, in: window)
            guard !cgRect.isNull, !cgRect.isEmpty,
                  cgRect.width.isFinite, cgRect.height.isFinite,
                  cgRect.width > 0.5, cgRect.height > 0.5,
                  cgRect.intersects(clipRect) else {
                continue
            }

            let candidate = accessibilityCandidate(for: element, cgRect: cgRect, context: context)

            // Avoid duplicating UIKit controls (like UISwitch wrappers) or already-extracted controls/layers at the same rect.
            if let existingIndex = findMatchingEntryIndex(for: candidate.rect, role: candidate.role, in: entries) {
                merge(candidate, intoEntryAt: existingIndex, entries: &entries)
                continue
            }
            appendNode(for: candidate, into: &entries, nextZIndex: &nextZIndex, nextID: &nextID)
        }
    }

    /// The element's frame in the window's coordinate space.
    static func accessibilityRect(of element: NSObject, in window: UIWindow) -> CGRect {
        let screenFrame = element.accessibilityFrame
        if let screenSpace = window.windowScene?.screen.coordinateSpace {
            return screenSpace.convert(screenFrame, to: window)
        }
        return CGRect(
            x: screenFrame.origin.x - window.frame.origin.x,
            y: screenFrame.origin.y - window.frame.origin.y,
            width: screenFrame.width,
            height: screenFrame.height
        )
    }

    static func accessibilityCandidate(for element: NSObject, cgRect: CGRect, context: CaptureContext) -> AccessibilityCandidate {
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
        let textUnmasked = !blockedByID && !isTextEntryElement(element) && context.isTextUnmasked(in: cgRect)
        let textResult = rawLabel.map { classifyText($0, safeLabels: context.safeLabels, unmasked: textUnmasked) }

        let role: WireframeRole
        if blockedByID {
            role = .container
        } else if Self.isIndeterminateProgress(traits: traits, value: element.accessibilityValue) {
            role = .icon
        } else if traits.contains(.toggleButton) {
            role = .switch
        } else if traits.contains(.button) || traits.contains(.link) {
            role = .button
        } else if traits.contains(.image) {
            role = (rawIdentifier == nil && cgRect.width <= 36 && cgRect.height <= 36) ? .icon : .image
        } else if traits.contains(.staticText) || traits.contains(.header) || textResult != nil {
            role = .text
        } else {
            role = .container
        }

        let isToggle = traits.contains(.toggleButton)
        if isToggle || role == .switch || role == .checkbox || role == .radio,
           traits.contains(.selected) || Self.isOnValue(element.accessibilityValue) {
            state.insert(.checked)
        }
        let blocked = blockedByID || role == .image
        let inferredIcon: String? = if blocked {
            nil
        } else if Self.isIndeterminateProgress(traits: traits, value: element.accessibilityValue) {
            spinnerIconKey
        } else if rawIdentifier?.hasPrefix("monitor-camera-") != true {
            inferIconKey(identifier: rawIdentifier, label: rawLabel)
        } else {
            nil
        }
        return AccessibilityCandidate(rect: wireRect, role: role, state: state, scrubbedIdentifier: scrubbedIdentifier,
                                      isHeading: traits.contains(.header), blocked: blocked, inferredIcon: inferredIcon, text: textResult)
    }

    /// An indeterminate loading indicator as accessibility sees it (SwiftUI `ProgressView()`): it updates frequently, has no
    /// value (a determinate one reads "50%") and is not a button, image, link or text. The label ("In progress") is never kept.
    static func isIndeterminateProgress(traits: UIAccessibilityTraits, value: String?) -> Bool {
        guard traits.contains(.updatesFrequently), value?.isEmpty ?? true else { return false }
        return traits.isDisjoint(with: [.button, .link, .image, .staticText, .header, .toggleButton, .adjustable])
    }

    /// The value of a toggle, read as a yes/no only (the text itself is never kept).
    static func isOnValue(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["1", "on", "true", "yes", "checked", "selected"].contains(value.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Folds an accessibility element into the node already captured at the same rect.
    static func merge(_ candidate: AccessibilityCandidate, intoEntryAt existingIndex: Int, entries: inout [WireframeNode]) {
        if entries[existingIndex].identifier == nil, let scrubbedIdentifier = candidate.scrubbedIdentifier {
            entries[existingIndex].identifier = scrubbedIdentifier
        }
        entries[existingIndex].state.formUnion(candidate.state)
        if candidate.isHeading {
            var updatedStyle = entries[existingIndex].style ?? WireframeStyle()
            updatedStyle.isHeading = true
            entries[existingIndex].style = updatedStyle
        }
        if candidate.blocked {
            entries[existingIndex].blocked = true
            entries[existingIndex].label = nil
            entries[existingIndex].maskedTextLength = 0
            entries[existingIndex].textUnmasked = false
            entries[existingIndex].icon = nil
            return
        }
        if let inferredIcon = candidate.inferredIcon {
            assignInferredIcon(inferredIcon, forMergedEntryAt: existingIndex, rect: candidate.rect, entries: &entries)
        }
        mergeText(of: candidate, intoEntryAt: existingIndex, entries: &entries)
    }

    static func assignInferredIcon(_ inferredIcon: String, forMergedEntryAt existingIndex: Int, rect wireRect: WireframeRect,
                                   entries: inout [WireframeNode]) {
        if entries[existingIndex].role == .icon, entries[existingIndex].icon == nil {
            entries[existingIndex].icon = inferredIcon
            return
        }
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

    static func mergeText(of candidate: AccessibilityCandidate, intoEntryAt existingIndex: Int, entries: inout [WireframeNode]) {
        if entries[existingIndex].role == .text {
            if let textResult = candidate.text {
                entries[existingIndex].label = textResult.label
                entries[existingIndex].maskedTextLength = textResult.maskedLength
                entries[existingIndex].textUnmasked = textResult.unmasked
            }
        } else if entries[existingIndex].role == .container, candidate.role == .button {
            entries[existingIndex].role = .button
            let hasChildText = entries.enumerated().contains { idx, other in
                idx != existingIndex && other.role == .text && candidate.rect.contains(other.rect, tolerance: 4)
            }
            if !hasChildText, let textResult = candidate.text {
                entries[existingIndex].label = textResult.label
                entries[existingIndex].maskedTextLength = textResult.maskedLength
                entries[existingIndex].textUnmasked = textResult.unmasked
            }
        }
    }

    /// Appends a node for an accessibility element no captured node covers.
    static func appendNode(for candidate: AccessibilityCandidate, into entries: inout [WireframeNode],
                           nextZIndex: inout Int, nextID: inout Int) {
        let wireRect = candidate.rect
        let blocked = candidate.blocked
        if !blocked, let inferredIcon = candidate.inferredIcon {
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
            if entries[switchIdx].identifier == nil, let scrubbedIdentifier = candidate.scrubbedIdentifier {
                entries[switchIdx].identifier = scrubbedIdentifier
            }
            return
        }

        var style = WireframeStyle()
        style.isHeading = candidate.isHeading
        if isOverDarkBackground(wireRect, priorNodes: entries) {
            style.textColor = "#ffffff"
        }

        let role = candidate.role
        let nodeIcon: String? = if !blocked && (role == .icon || (role == .button && wireRect.width <= 64 && wireRect.height <= 56 && candidate.text == nil)) {
            candidate.inferredIcon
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
            identifier: candidate.scrubbedIdentifier,
            label: blocked ? nil : candidate.text?.label,
            maskedTextLength: blocked ? 0 : (candidate.text?.maskedLength ?? 0),
            textUnmasked: !blocked && (candidate.text?.unmasked ?? false),
            state: candidate.state,
            blocked: blocked,
            icon: nodeIcon,
            style: style.isEmpty ? nil : style
        ))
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

    static let spinnerIconKey = "spinner"
    /// The same ring standing still
    static let ringIconKey = "progress-ring"

    static let allowedIconKeys: Set<String> = [
        "back", "close", "add", "profile", "settings", "camera", "monitor",
        "delete", "people", "info", "lock", "bell", "check", "chevron-right",
        "menu", "wifi", "sparkles", spinnerIconKey,
    ]

    static func inferIconKey(from raw: String, maxWords: Int) -> String? {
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
        // "Add camera", "plus.circle": the verb wins over the noun that follows it
        if let first = tokens.first, ["add", "plus", "new", "create"].contains(first) || tokenSet.contains("plus") {
            return "add"
        }
        // "play" is not a monitor: a play glyph gets no inferred key (state one with `telemetryReplayIcon`)
        if tokenSet.contains("monitor") {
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

    static func findMatchingEntryIndex(for rect: WireframeRect, role: WireframeRole,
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

    static func maxZIndex(in nodes: [WireframeNode]) -> Int {
        var highest = Int.min
        for node in nodes {
            if node.zIndex > highest { highest = node.zIndex }
            let childMax = maxZIndex(in: node.children)
            if childMax > highest { highest = childMax }
        }
        return highest
    }

    static func rootRole(for window: UIWindow) -> WireframeRole {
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
#endif
