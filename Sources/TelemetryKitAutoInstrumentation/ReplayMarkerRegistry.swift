import Foundation
import TelemetryKit

/// Platform-free marker metadata registered by `.telemetryReplay(...)` and merged during wireframe capture.
struct ReplayMarkerEntry: Equatable, Sendable {
    var markerID: Int
    var role: WireframeRole
    var rect: WireframeRect
    var identifier: String?
    var blocked: Bool
    var icon: String?
    var zIndex: Int
    /// The state the app declared for a checkbox or radio row (nil: not declared).
    var checked: Bool?
    /// Set by watchOS markers, which declare their text and look (there is no view tree to read them from).
    var label: String?
    var maskedTextLength = 0
    var textUnmasked = false
    var style: WireframeStyle?

    init(markerID: Int, role: WireframeRole, rect: WireframeRect, identifier: String?,
         blocked: Bool, icon: String? = nil, zIndex: Int, checked: Bool? = nil) {
        self.checked = checked
        self.markerID = markerID
        self.role = role
        self.rect = rect
        self.identifier = identifier
        self.blocked = blocked
        self.icon = icon
        self.zIndex = zIndex
    }
}

extension ReplayMarkerEntry {
    /// `checked` and `selected` for a checkbox or radio row the app declared (`checked: true`), none for `false`.
    var declaredState: Set<NodeState> {
        guard role == .checkbox || role == .radio, checked == true else { return [] }
        return [.checked, .selected]
    }
}

/// Platform-free spatial hierarchy builder and throttler so companion logic is unit-testable on macOS.
enum ReplayMarkerTree {
    /// Builds a nested `WireframeNode` hierarchy from flat markers sorted by enclosing area.
    static func buildNodes(from entries: [ReplayMarkerEntry], nextID: inout Int) -> [WireframeNode] {
        let visible = entries.filter { $0.rect.width > 0 && $0.rect.height > 0 }
            .sorted { lhs, rhs in
                let lhsArea = lhs.rect.width * lhs.rect.height
                let rhsArea = rhs.rect.width * rhs.rect.height
                if lhsArea != rhsArea { return lhsArea > rhsArea }
                return lhs.zIndex < rhs.zIndex
            }
        var roots: [WireframeNode] = []
        for entry in visible {
            let nodeID = nextID
            nextID += 1
            let node = WireframeNode(
                id: nodeID,
                role: entry.role,
                rect: entry.rect,
                zIndex: entry.zIndex,
                identifier: entry.identifier,
                label: entry.blocked ? nil : entry.label,
                maskedTextLength: entry.blocked ? 0 : entry.maskedTextLength,
                textUnmasked: !entry.blocked && entry.textUnmasked,
                state: entry.declaredState,
                blocked: entry.blocked,
                icon: entry.blocked ? nil : entry.icon,
                style: entry.style
            )
            _ = insert(node, into: &roots)
        }
        sortByZIndex(&roots)
        return roots
    }

    private static func sortByZIndex(_ nodes: inout [WireframeNode]) {
        nodes.sort { $0.zIndex < $1.zIndex }
        for index in nodes.indices {
            sortByZIndex(&nodes[index].children)
        }
    }

    /// Merges SwiftUI markers into UIKit child nodes, enriching matching frames and nesting remaining markers.
    static func merge(uiKitChildren: [WireframeNode], markers: [ReplayMarkerEntry], nextID: inout Int) -> [WireframeNode] {
        guard !markers.isEmpty else { return uiKitChildren }
        var children = uiKitChildren
        var remaining: [ReplayMarkerEntry] = []

        for marker in markers {
            if enrichMatchingNode(in: &children, with: marker) { continue }
            remaining.append(marker)
        }
        let markerNodes = buildNodes(from: remaining, nextID: &nextID)
        return children + markerNodes
    }

    private static func enrichMatchingNode(in nodes: inout [WireframeNode], with marker: ReplayMarkerEntry) -> Bool {
        for index in nodes.indices {
            if enrichMatchingNode(in: &nodes[index].children, with: marker) { return true }
            if nodes[index].role != .container, nodes[index].rect.approximatelyEquals(marker.rect, tolerance: 2) {
                if marker.role != .container { nodes[index].role = marker.role }
                if let checked = marker.checked, marker.role == .checkbox || marker.role == .radio {
                    if checked {
                        nodes[index].state.formUnion([.checked, .selected])
                    } else {
                        nodes[index].state.subtract([.checked, .selected])
                    }
                }
                if nodes[index].identifier == nil, let id = marker.identifier { nodes[index].identifier = id }
                if marker.zIndex > nodes[index].zIndex { nodes[index].zIndex = marker.zIndex }
                if marker.blocked {
                    nodes[index].blocked = true
                    nodes[index].children = []
                    nodes[index].label = nil
                    nodes[index].maskedTextLength = 0
                    nodes[index].icon = nil
                } else if nodes[index].icon == nil, let icon = marker.icon {
                    nodes[index].icon = icon
                }
                return true
            }
        }
        return false
    }

    private enum InsertResult {
        case inserted
        case blocked
        case notContained
    }

    private static func insert(_ node: WireframeNode, into siblings: inout [WireframeNode]) -> InsertResult {
        var bestIndex: Int?
        var bestArea = Double.greatestFiniteMagnitude
        // An icon is recorded without children: what lies inside one, such as a logo in a spinner, goes beside it
        for (index, candidate) in siblings.enumerated() where candidate.role != .icon && candidate.rect.contains(node.rect, tolerance: 2) {
            let area = candidate.rect.width * candidate.rect.height
            if area < bestArea {
                bestArea = area
                bestIndex = index
            }
        }
        guard let index = bestIndex else { return appendTopLevel(node, to: &siblings) }
        if siblings[index].blocked && node.zIndex <= siblings[index].zIndex {
            return .blocked
        }
        switch insert(node, into: &siblings[index].children) {
        case .inserted:
            return .inserted
        case .blocked:
            return .blocked
        case .notContained:
            siblings[index].children.append(node)
            return .inserted
        }
    }

    private static func appendTopLevel(_ node: WireframeNode, to siblings: inout [WireframeNode]) -> InsertResult {
        siblings.append(node)
        return .inserted
    }
}

/// Platform-free settle-debounce state machine for capture triggers (zero idle timers). A change reschedules the capture to
/// `settle` seconds later, so a burst of changes (a screen transition, a crossfade) gives one snapshot after it is over;
/// continuous changes still give one snapshot `maxWait` seconds after the first unsettled change. Captures stay at least
/// `interval` seconds apart.
struct ReplayCaptureThrottler: Sendable {
    private(set) var lastCaptureTime: TimeInterval?
    /// The first change that no snapshot has covered yet.
    private(set) var firstChangeTime: TimeInterval?

    var pending: Bool { firstChangeTime != nil }

    /// Notes a change at `now` and returns how long to wait before capturing; each change restarts the wait.
    mutating func noteChange(now: TimeInterval, interval: TimeInterval, settle: TimeInterval, maxWait: TimeInterval) -> TimeInterval {
        let first = firstChangeTime ?? now
        firstChangeTime = first
        var delay = min(max(0, settle), max(0, first + maxWait - now))
        if let last = lastCaptureTime {
            delay = max(delay, last + interval - now)
        }
        return max(0, delay)
    }

    /// While a finger moves something (a list, a pull to refresh): how long until the next snapshot. At most five a second, and
    /// fewer where one takes long (`cost`), so that snapshots use at most a twentieth of the main thread's time.
    func movingDelay(now: TimeInterval, interval: TimeInterval, cost: TimeInterval) -> TimeInterval {
        guard let last = lastCaptureTime else { return 0 }
        return max(0, last + min(max(0.2, cost * 20), max(0.2, interval)) - now)
    }

    mutating func didCapture(at now: TimeInterval) {
        lastCaptureTime = now
        firstChangeTime = nil
    }

    mutating func cancelPending() {
        firstChangeTime = nil
    }
}

#if canImport(UIKit) && !os(watchOS) && canImport(SwiftUI)
import SwiftUI
import UIKit

/// Non-interactive view backing `.telemetryReplay(...)` to supply exact window bounds and hosting view context.
@MainActor
final class ReplayMarkerView: UIView {
    var role: WireframeRole = .container
    var identifier: String?
    var blocked = false
    var icon: String?
    var checked: Bool?
    /// Set by `.telemetryReplayOccludes(_:)`: the marker then draws an opaque layer instead of enriching a node.
    var occludesColor: UIColor?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            ReplayMarkerRegistry.remove(self)
        } else {
            ReplayMarkerRegistry.add(self)
        }
    }
}

@MainActor
enum ReplayMarkerRegistry {
    private final class Weak {
        weak var view: ReplayMarkerView?
        init(_ view: ReplayMarkerView) { self.view = view }
    }

    private static var markers: [Weak] = []

    static func add(_ view: ReplayMarkerView) {
        markers.removeAll { $0.view == nil || $0.view === view }
        markers.append(Weak(view))
    }

    static func remove(_ view: ReplayMarkerView) {
        markers.removeAll { $0.view == nil || $0.view === view }
    }

    static func entries(in window: UIWindow, under ancestor: UIView? = nil, excluding claimed: Set<Int>,
                        baseZ: Int = 0) -> [ReplayMarkerEntry] {
        markers.removeAll { $0.view == nil }
        var found: [(path: [Int], entry: ReplayMarkerEntry)] = []
        for entry in markers {
            guard let view = entry.view, view.window === window, view.occludesColor == nil else { continue }
            let markerID = ObjectIdentifier(view).hashValue
            guard !claimed.contains(markerID) else { continue }
            if let ancestor, !view.isDescendant(of: ancestor) { continue }
            guard isHierarchyVisible(view, in: window) else { continue }
            let cgRect = view.convert(view.bounds, to: window)
            guard cgRect.width > 0, cgRect.height > 0, cgRect.intersects(window.bounds) else { continue }
            let rect = WireframeRect(left: Double(cgRect.origin.x), top: Double(cgRect.origin.y),
                                     width: Double(cgRect.width), height: Double(cgRect.height))
            let cleanID = view.identifier.flatMap { id -> String? in
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : TelemetryScrub.default.text(trimmed)
            }
            let cleanIcon = sanitizeIcon(view.icon)
            found.append((drawOrderPath(of: view), ReplayMarkerEntry(
                markerID: markerID,
                role: view.role,
                rect: rect,
                identifier: cleanID,
                blocked: view.blocked,
                icon: view.blocked ? nil : cleanIcon,
                zIndex: 0,
                checked: view.checked
            )))
        }
        // Stacking follows draw order (a later subview is above an earlier one), not registration order.
        found.sort { $0.path.lexicographicallyPrecedes($1.path) }
        return found.enumerated().map { index, item in
            var entry = item.entry
            entry.zIndex = baseZ + index
            return entry
        }
    }

    private static let iconKeyPattern = try? NSRegularExpression(pattern: "^[a-z0-9_-]{1,32}$")

    private static func sanitizeIcon(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.count <= 32,
              let regex = iconKeyPattern else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return regex.firstMatch(in: trimmed, range: range) != nil ? trimmed : nil
    }

    private static func isHierarchyVisible(_ view: UIView, in window: UIWindow) -> Bool {
        var current: UIView? = view
        while let node = current {
            if node.isHidden || node.alpha <= 0.01 { return false }
            if node === window { return true }
            current = node.superview
        }
        return false
    }

    /// The subview indices from the window down to the view; comparing two paths compares their draw order.
    private static func drawOrderPath(of view: UIView) -> [Int] {
        var path: [Int] = []
        var current = view
        while let parent = current.superview {
            path.append(parent.subviews.firstIndex(of: current) ?? 0)
            current = parent
        }
        return path.reversed()
    }
}

private struct ReplayMarker: UIViewRepresentable {
    let role: WireframeRole
    let id: String?
    let blocked: Bool
    let icon: String?
    var checked: Bool?
    var occludesColor: UIColor?

    func makeUIView(context: Context) -> ReplayMarkerView {
        let view = ReplayMarkerView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.backgroundColor = .clear
        view.role = role
        view.identifier = id
        view.blocked = blocked
        view.icon = icon
        view.checked = checked
        view.occludesColor = occludesColor
        return view
    }

    func updateUIView(_ view: ReplayMarkerView, context: Context) {
        view.role = role
        view.identifier = id
        view.blocked = blocked
        view.icon = icon
        view.checked = checked
        view.occludesColor = occludesColor
    }
}

public extension View {
    /// Marks this SwiftUI view for session replay wireframes with a semantic `role`, optional `id`, `blocked` redaction, or `icon`.
    /// `checked` declares the state of a `.checkbox` or `.radio` row (`true`: checked and selected, `false`: neither); `nil` leaves
    /// the state to what accessibility reports.
    func telemetryReplay(_ role: WireframeRole = .container, id: String? = nil, blocked: Bool = false, icon: String? = nil,
                         checked: Bool? = nil) -> some View {
        background(ReplayMarker(role: role, id: id, blocked: blocked, icon: icon, checked: checked))
    }

    /// The declaration watchOS needs (`text`, `style`, `above`), for views shared with a watch app: here they are read from the view itself.
    func telemetryReplay(_ role: WireframeRole = .text, id: String? = nil, blocked: Bool = false, icon: String? = nil,
                         checked: Bool? = nil, text: String?, style: WireframeStyle? = nil, above: Bool = false) -> some View {
        telemetryReplay(role, id: id, blocked: blocked, icon: icon, checked: checked)
    }

    /// Declares this view an opaque layer for session replay wireframes (a sign-in shield, a privacy screen): the replay draws
    /// its bounds in `background`, fully opaque, above everything drawn before it and below the view's own content.
    func telemetryReplayOccludes(_ background: Color) -> some View {
        self.background(ReplayMarker(role: .container, id: nil, blocked: false, icon: nil, occludesColor: UIColor(background)))
    }
}
#elseif canImport(SwiftUI) && !os(watchOS)
import SwiftUI

public extension View {
    /// Marks this SwiftUI view for session replay wireframes with a semantic `role`, optional `id`, `blocked` redaction, or `icon`.
    /// `checked` declares the state of a `.checkbox` or `.radio` row (`true`: checked and selected, `false`: neither); `nil` leaves
    /// the state to what accessibility reports.
    func telemetryReplay(_ role: WireframeRole = .container, id: String? = nil, blocked: Bool = false, icon: String? = nil,
                         checked: Bool? = nil) -> some View {
        self
    }

    /// The declaration watchOS needs (`text`, `style`, `above`), for views shared with a watch app: here they are read from the view itself.
    func telemetryReplay(_ role: WireframeRole = .text, id: String? = nil, blocked: Bool = false, icon: String? = nil,
                         checked: Bool? = nil, text: String?, style: WireframeStyle? = nil, above: Bool = false) -> some View {
        telemetryReplay(role, id: id, blocked: blocked, icon: icon, checked: checked)
    }

    /// Declares this view an opaque layer for session replay wireframes (a sign-in shield, a privacy screen): the replay draws
    /// its bounds in `background`, fully opaque, above everything drawn before it and below the view's own content.
    func telemetryReplayOccludes(_ background: Color) -> some View {
        self
    }
}
#endif
