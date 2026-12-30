import Foundation

/// A rectangle in window point coordinates.
public struct WireframeRect: Equatable, Hashable, Sendable {
    public static let zero = WireframeRect(left: 0, top: 0, width: 0, height: 0)

    public var left: Double
    public var top: Double
    public var width: Double
    public var height: Double

    public init(left: Double, top: Double, width: Double, height: Double) {
        self.left = left.isFinite ? left : 0
        self.top = top.isFinite ? top : 0
        self.width = width.isFinite ? max(0, width) : 0
        self.height = height.isFinite ? max(0, height) : 0
    }

    public var right: Double { left + width }
    public var bottom: Double { top + height }

    public func contains(x: Double, y: Double) -> Bool {
        x >= left && x <= right && y >= top && y <= bottom
    }

    public func contains(_ other: WireframeRect, tolerance: Double = 2) -> Bool {
        other.left >= left - tolerance && other.top >= top - tolerance
            && other.right <= right + tolerance && other.bottom <= bottom + tolerance
    }

    public func approximatelyEquals(_ other: WireframeRect, tolerance: Double = 2) -> Bool {
        abs(left - other.left) <= tolerance && abs(top - other.top) <= tolerance
            && abs(width - other.width) <= tolerance && abs(height - other.height) <= tolerance
    }
}

/// Semantic role of a wireframe node in the synthetic DOM.
public enum WireframeRole: String, Equatable, Hashable, Sendable, CaseIterable {
    case container
    case text
    case button
    case input
    case `switch`
    case checkbox
    case radio
    case tab
    case icon
    case image
    case video
    case dialog
    case sheet
    case scroll
    case webview
}

/// Interactive/accessibility state flags of a wireframe node.
public enum NodeState: String, Equatable, Hashable, Sendable, CaseIterable {
    case disabled
    case checked
    case selected
    case focused
}

/// Privacy-safe visual style hints extracted from native UI components (colors, borders, typography).
public struct WireframeStyle: Equatable, Hashable, Sendable {
    public var backgroundColor: String?
    public var borderColor: String?
    public var borderWidth: Double?
    public var cornerRadius: Double?
    public var textColor: String?
    public var fontSize: Double?
    public var fontWeight: Int?
    public var textAlign: String?
    public var isHeading: Bool

    public init(backgroundColor: String? = nil, borderColor: String? = nil, borderWidth: Double? = nil,
                cornerRadius: Double? = nil, textColor: String? = nil, fontSize: Double? = nil,
                fontWeight: Int? = nil, textAlign: String? = nil, isHeading: Bool = false) {
        self.backgroundColor = backgroundColor
        self.borderColor = borderColor
        self.borderWidth = borderWidth.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.cornerRadius = cornerRadius.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.textColor = textColor
        self.fontSize = fontSize.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.fontWeight = fontWeight
        self.textAlign = textAlign
        self.isHeading = isHeading
    }

    public var isEmpty: Bool {
        backgroundColor == nil && borderColor == nil && borderWidth == nil && cornerRadius == nil
            && textColor == nil && fontSize == nil && fontWeight == nil && textAlign == nil && !isHeading
    }
}

/// A single UI element captured in a wireframe snapshot.
public struct WireframeNode: Equatable, Hashable, Sendable {
    public var id: Int
    public var role: WireframeRole
    public var rect: WireframeRect
    public var zIndex: Int
    public var identifier: String?
    /// Populated only when matched against `ReplayConfiguration.safeLabels`; nil renders masked.
    public var label: String?
    /// Bucketed hint (0, 4, 8, 16) for placeholder bar width when text is masked.
    public var maskedTextLength: Int
    /// Set by capture when `ReplayConfiguration.unmaskedIdentifiers` covers this node: `label` is then recorded as is (the
    /// encoder still masks blocked nodes and inputs).
    public var textUnmasked: Bool
    public var state: Set<NodeState>
    public var blocked: Bool
    public var icon: String?
    public var style: WireframeStyle?
    public var children: [WireframeNode]

    public init(id: Int, role: WireframeRole, rect: WireframeRect, zIndex: Int = 0, identifier: String? = nil,
                label: String? = nil, maskedTextLength: Int = 0, textUnmasked: Bool = false, state: Set<NodeState> = [],
                blocked: Bool = false, icon: String? = nil, style: WireframeStyle? = nil, children: [WireframeNode] = []) {
        self.id = id
        self.role = role
        self.rect = rect
        self.zIndex = zIndex
        self.identifier = identifier
        self.label = label
        self.textUnmasked = textUnmasked
        self.maskedTextLength = maskedTextLength
        self.state = state
        self.blocked = blocked
        self.icon = icon
        self.style = style
        self.children = children
    }

    /// Quantizes a raw character count into 0, 4, 8, or 16 so exact text lengths do not leak.
    public static func bucketLength(_ count: Int) -> Int {
        switch count {
        case ...0: 0
        case 1...4: 4
        case 5...8: 8
        default: 16
        }
    }
}

/// An immutable wireframe representation of the visible UI hierarchy.
public struct WireframeSnapshot: Equatable, Hashable, Sendable {
    public var timestampMs: Int64
    public var viewportWidth: Int
    public var viewportHeight: Int
    public var screenName: String?
    public var roots: [WireframeNode]
    /// Theme detected at capture time, nil when unknown.
    public var theme: ReplayTheme?

    public init(timestampMs: Int64, viewportWidth: Int, viewportHeight: Int, screenName: String? = nil, roots: [WireframeNode] = [],
                theme: ReplayTheme? = nil) {
        self.theme = theme
        self.timestampMs = timestampMs
        self.viewportWidth = max(0, viewportWidth)
        self.viewportHeight = max(0, viewportHeight)
        self.screenName = screenName
        self.roots = roots
    }

    /// Returns the topmost deepest node containing `(x, y)` in window point coordinates.
    public func hitTest(x: Double, y: Double) -> WireframeNode? {
        for root in roots.sorted(by: { $0.zIndex > $1.zIndex }) {
            if let hit = Self.hitTest(node: root, x: x, y: y) { return hit }
        }
        return nil
    }

    package func contains(where matches: (WireframeNode) -> Bool) -> Bool {
        func has(_ node: WireframeNode) -> Bool { matches(node) || node.children.contains(where: has) }
        return roots.contains(where: has)
    }

    /// Whether any text field is there, also one with something else drawn above it
    func hasInput(x: Double, y: Double) -> Bool {
        func has(_ node: WireframeNode) -> Bool { (node.role == .input && node.rect.contains(x: x, y: y)) || node.children.contains(where: has) }
        return roots.contains(where: has)
    }

    private static func hitTest(node: WireframeNode, x: Double, y: Double) -> WireframeNode? {
        guard node.rect.contains(x: x, y: y) else { return nil }
        for child in node.children.sorted(by: { $0.zIndex > $1.zIndex }) {
            if let hit = hitTest(node: child, x: x, y: y) { return hit }
        }
        return node
    }
}

/// Structural fingerprint ignoring `timestampMs` and sub-0.5 pt layout jitter for snapshot deduplication.
struct WireframeFingerprint: Hashable, Sendable {
    private struct StyleKey: Hashable, Sendable {
        var backgroundColor: String?
        var borderColor: String?
        var borderWidth: Int?
        var cornerRadius: Int?
        var textColor: String?
        var fontSize: Int?
        var fontWeight: Int?
        var textAlign: String?
        var isHeading: Bool

        init(_ style: WireframeStyle) {
            backgroundColor = style.backgroundColor
            borderColor = style.borderColor
            borderWidth = style.borderWidth.map(NodeKey.quantize)
            cornerRadius = style.cornerRadius.map(NodeKey.quantize)
            textColor = style.textColor
            fontSize = style.fontSize.map(NodeKey.quantize)
            fontWeight = style.fontWeight
            textAlign = style.textAlign
            isHeading = style.isHeading
        }
    }

    private struct NodeKey: Hashable, Sendable {
        var role: WireframeRole
        var left: Int
        var top: Int
        var width: Int
        var height: Int
        var zIndex: Int
        var identifier: String?
        var label: String?
        var maskedTextLength: Int
        var textUnmasked: Bool
        var state: Set<NodeState>
        var blocked: Bool
        var icon: String?
        var style: StyleKey?
        var children: [NodeKey]

        init(_ node: WireframeNode) {
            role = node.role
            left = Self.quantize(node.rect.left)
            top = Self.quantize(node.rect.top)
            width = Self.quantize(node.rect.width)
            height = Self.quantize(node.rect.height)
            zIndex = node.zIndex
            identifier = node.identifier
            label = node.label
            maskedTextLength = WireframeNode.bucketLength(node.maskedTextLength)
            textUnmasked = node.textUnmasked
            state = node.state
            blocked = node.blocked
            icon = node.icon
            style = node.style.flatMap { $0.isEmpty ? nil : StyleKey($0) }
            children = node.children.map(NodeKey.init)
        }

        static func quantize(_ value: Double) -> Int {
            Int((value * 2).rounded())
        }
    }

    private let viewportWidth: Int
    private let viewportHeight: Int
    private let screenName: String?
    private let roots: [NodeKey]
    private let theme: ReplayTheme?

    init(_ snapshot: WireframeSnapshot, theme: ReplayTheme? = nil) {
        self.theme = theme ?? snapshot.theme
        viewportWidth = snapshot.viewportWidth
        viewportHeight = snapshot.viewportHeight
        screenName = snapshot.screenName
        roots = snapshot.roots.map(NodeKey.init)
    }
}
