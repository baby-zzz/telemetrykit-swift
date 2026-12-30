import Foundation

/// A single touch interaction point captured from the window.
public struct WireframeTouch: Equatable, Sendable {
    public var timestampMs: Int64
    public var x: Double
    public var y: Double
    public var targetNodeID: Int?

    public init(timestampMs: Int64, x: Double, y: Double, targetNodeID: Int? = nil) {
        self.timestampMs = timestampMs
        self.x = x.isFinite ? x : 0
        self.y = y.isFinite ? y : 0
        self.targetNodeID = targetNodeID
    }
}

/// Where a finger was, and when
public struct WireframeTouchPoint: Equatable, Sendable {
    public var timestampMs: Int64
    public var x: Double
    public var y: Double

    public init(timestampMs: Int64, x: Double, y: Double) {
        self.timestampMs = timestampMs
        self.x = x.isFinite ? x : 0
        self.y = y.isFinite ? y : 0
    }
}

/// One finger's part in a gesture: it came down, moved along a path, was lifted. `pointer` tells fingers apart that are down
/// together (0 for the first).
public struct WireframePointerEvent: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case start, move, end, cancel
        /// The gesture was a tap
        case click
    }

    public var pointer: Int
    public var action: Action
    /// The path of `move`, oldest first; one point otherwise
    public var points: [WireframeTouchPoint]

    public init(pointer: Int, action: Action, point: WireframeTouchPoint) {
        self.pointer = pointer
        self.action = action
        points = [point]
    }

    public init(pointer: Int, path: [WireframeTouchPoint]) {
        self.pointer = pointer
        action = .move
        points = path
    }
}

/// Client-side mirror of `infra/monitoring/session-replay/lib.js` tripwires.
public enum ReplayTripwire {
    private static let patterns: [NSRegularExpression] = {
        let specs: [(String, NSRegularExpression.Options)] = [
            ("eyJ[A-Za-z0-9_-]{8,}\\.eyJ[A-Za-z0-9_-]{8,}", []),
            ("data:image/(?:png|jpe?g|webp|gif|bmp|avif);base64,", [.caseInsensitive]),
            ("data:(?:video|audio)/", [.caseInsensitive]),
        ]
        return specs.compactMap { try? NSRegularExpression(pattern: $0.0, options: $0.1) }
    }()

    /// Returns true if `text` matches any forbidden pattern (JWTs, inline raster images, video/audio data URLs), failing closed.
    public static func containsForbiddenContent(_ text: String) -> Bool {
        guard patterns.count == 3 else { return true }
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    /// Validates that a serialized JSON array of rrweb events passes tripwires and contains only allowed event types.
    public static func isValidChunkJSON(_ text: String) -> Bool {
        guard !containsForbiddenContent(text), let data = text.data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !events.isEmpty, events.count <= 20_000 else {
            return false
        }
        for event in events {
            guard let type = event["type"] as? Int, event["timestamp"] is NSNumber else { return false }
            if type == 5 || type == 6 { return false }
        }
        return true
    }
}

/// Serialized rrweb v2 DOM node (`serializedNodeWithId`).
public struct RrwebNode: Codable, Equatable, Sendable {
    public var id: Int
    public var type: Int
    public var name: String?
    public var publicId: String?
    public var systemId: String?
    public var tagName: String?
    public var attributes: [String: String]?
    public var childNodes: [RrwebNode]?
    public var textContent: String?
    public var isStyle: Bool?

    static func document(id: Int, childNodes: [RrwebNode]) -> RrwebNode {
        RrwebNode(id: id, type: 0, childNodes: childNodes)
    }

    static func documentType(id: Int) -> RrwebNode {
        RrwebNode(id: id, type: 1, name: "html", publicId: "", systemId: "")
    }

    static func element(id: Int, tagName: String, attributes: [String: String] = [:], childNodes: [RrwebNode] = []) -> RrwebNode {
        RrwebNode(id: id, type: 2, tagName: tagName, attributes: attributes, childNodes: childNodes)
    }

    static func text(id: Int, content: String, isStyle: Bool? = nil) -> RrwebNode {
        RrwebNode(id: id, type: 3, textContent: content, isStyle: isStyle)
    }
}

/// Standard `rrweb` v2 event envelope (`type`: 2 FullSnapshot, 3 IncrementalSnapshot, 4 Meta).
public struct RrwebEvent: Codable, Equatable, Sendable {
    public struct Offset: Codable, Equatable, Sendable {
        public var top: Int
        public var left: Int
    }

    public enum EventData: Equatable, Sendable {
        case meta(href: String, width: Int, height: Int)
        case fullSnapshot(node: RrwebNode, initialOffset: Offset)
        case mouseInteraction(source: Int, type: Int, id: Int, x: Double, y: Double, pointerType: Int)
        /// A finger's start, end or tap (`source: 2`), with the finger's number
        case touch(type: Int, id: Int, x: Double, y: Double, pointer: Int)
        /// A finger's path (`source: 6`)
        case touchMove(positions: [TouchPosition], pointer: Int)
    }

    public struct TouchPosition: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var id: Int
        /// Milliseconds before the event's time, 0 or negative
        public var timeOffset: Int64
    }

    public var type: Int
    public var timestamp: Int64
    public var data: EventData

    enum CodingKeys: String, CodingKey {
        case type, timestamp, data
    }

    private struct MetaCoding: Codable {
        var href: String
        var width: Int
        var height: Int
    }

    private struct FullSnapshotCoding: Codable {
        var node: RrwebNode
        var initialOffset: Offset
    }

    private struct MouseInteractionCoding: Codable {
        var source: Int
        var type: Int
        var id: Int
        var x: Double
        var y: Double
        var pointerType: Int
        var pointer: Int?
    }

    private struct TouchMoveCoding: Codable {
        var source: Int
        var positions: [TouchPosition]
        var pointer: Int
    }

    private struct SourceCoding: Codable {
        var source: Int
    }

    public init(type: Int, timestamp: Int64, data: EventData) {
        self.type = type
        self.timestamp = timestamp
        self.data = data
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(Int.self, forKey: .type)
        timestamp = try container.decode(Int64.self, forKey: .timestamp)
        switch type {
        case 4:
            let meta = try container.decode(MetaCoding.self, forKey: .data)
            data = .meta(href: meta.href, width: meta.width, height: meta.height)
        case 2:
            let full = try container.decode(FullSnapshotCoding.self, forKey: .data)
            data = .fullSnapshot(node: full.node, initialOffset: full.initialOffset)
        case 3:
            if try container.decode(SourceCoding.self, forKey: .data).source == 6 {
                let move = try container.decode(TouchMoveCoding.self, forKey: .data)
                data = .touchMove(positions: move.positions, pointer: move.pointer)
                return
            }
            let mouse = try container.decode(MouseInteractionCoding.self, forKey: .data)
            if let pointer = mouse.pointer {
                data = .touch(type: mouse.type, id: mouse.id, x: mouse.x, y: mouse.y, pointer: pointer)
                return
            }
            data = .mouseInteraction(source: mouse.source, type: mouse.type, id: mouse.id, x: mouse.x, y: mouse.y, pointerType: mouse.pointerType)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unsupported rrweb event type \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(timestamp, forKey: .timestamp)
        switch data {
        case let .meta(href, width, height):
            try container.encode(MetaCoding(href: href, width: width, height: height), forKey: .data)
        case let .fullSnapshot(node, initialOffset):
            try container.encode(FullSnapshotCoding(node: node, initialOffset: initialOffset), forKey: .data)
        case let .mouseInteraction(source, interactionType, id, x, y, pointerType):
            try container.encode(MouseInteractionCoding(source: source, type: interactionType, id: id, x: x, y: y, pointerType: pointerType),
                                 forKey: .data)
        case let .touch(interactionType, id, x, y, pointer):
            try container.encode(MouseInteractionCoding(source: 2, type: interactionType, id: id, x: x, y: y, pointerType: 2, pointer: pointer),
                                 forKey: .data)
        case let .touchMove(positions, pointer):
            try container.encode(TouchMoveCoding(source: 6, positions: positions, pointer: pointer), forKey: .data)
        }
    }
}

/// Pure Foundation encoder turning `WireframeSnapshot` and `WireframeTouch` into standard `rrweb` v2 events.
public struct RrwebEncoder: Sendable {
    /// Result of encoding a `WireframeSnapshot`, preserving the mapping from wireframe node IDs to DOM node IDs.
    public struct EncodedSnapshot: Equatable, Sendable {
        public var event: RrwebEvent
        public var nodeIDMap: [Int: Int]
        public var bodyNodeID: Int
    }

    public static let inputMask = "******"

    /// Compact, self-contained wireframe stylesheet.
    public static let stylesheet = """
        *,*::before,*::after{box-sizing:border-box;}\
        body{margin:0;padding:0;background:#f1f5f9;color:#0f172a;font:13px/1.3 -apple-system,system-ui,sans-serif;}\
        .tk-node{position:fixed;overflow:hidden;display:flex;align-items:center;justify-content:center;text-align:center;}\
        .tk-container{background:transparent;border:none;}\
        .tk-text{border:none;background:transparent;justify-content:flex-start;text-align:left;padding:0;white-space:nowrap;color:#0f172a;}\
        .tk-heading{font-weight:700;font-size:16px;color:#0f172a;overflow:visible;}\
        .tk-button{background:#e0e7ff;border:1px solid #818cf8;border-radius:8px;font-weight:600;color:#1e1b4b;padding:0 8px;}\
        .tk-input{background:#ffffff;border:1px solid #cbd5e1;border-radius:8px;justify-content:flex-start;text-align:left;\
        padding:0 10px;color:#64748b;letter-spacing:2px;}\
        .tk-switch{position:fixed;border:1.5px solid #94a3b8;border-radius:999px;background:#cbd5e1;}\
        .tk-switch::before{content:'';position:absolute;top:2px;left:2px;height:calc(100% - 4px);aspect-ratio:1/1;border-radius:999px;\
        background:#ffffff;box-shadow:0 1px 2px rgba(0,0,0,0.25);}\
        .tk-switch.tk-checked{background:#2563eb;border-color:#1d4ed8;}\
        .tk-switch.tk-checked::before{left:auto;right:2px;}\
        .tk-checkbox{border:1.5px solid #64748b;border-radius:5px;background:#ffffff;}\
        .tk-checkbox.tk-checked{background:#2563eb;border-color:#1d4ed8;color:#ffffff;}\
        .tk-checkbox.tk-checked::before{content:'\\2713';font-size:12px;font-weight:700;line-height:1;}\
        .tk-radio{border:1.5px solid #64748b;border-radius:999px;background:#ffffff;}\
        .tk-radio.tk-checked{border-color:#2563eb;}\
        .tk-radio.tk-checked::before{content:'';width:50%;height:50%;border-radius:999px;background:#2563eb;}\
        .tk-row.tk-checkbox,.tk-row.tk-radio{border:none;border-radius:0;background:transparent;justify-content:flex-start;overflow:visible;}\
        .tk-row::before{content:'';position:absolute;left:12px;top:50%;width:20px;height:20px;margin-top:-10px;border:1.5px solid #64748b;\
        border-radius:5px;background:#ffffff;display:flex;align-items:center;justify-content:center;color:#ffffff;font-size:13px;font-weight:700;line-height:1;}\
        .tk-row.tk-radio::before{border-radius:999px;}\
        .tk-row.tk-checkbox.tk-checked::before{content:'\\2713';background:#2563eb;border-color:#1d4ed8;width:20px;height:20px;}\
        .tk-row.tk-radio.tk-checked::before{content:'';background:radial-gradient(circle,#2563eb 0 40%,#ffffff 44%);border-color:#2563eb;width:20px;height:20px;}\
        .tk-row.tk-selected{outline:none;background:rgba(37,99,235,0.08);}\
        .tk-selected{outline:2px solid #2563eb;background:#dbeafe;}\
        .tk-focused{outline:2px solid #f59e0b;}\
        .tk-disabled{opacity:0.45;}\
        .tk-tab{background:#ffffff;border-top:1px solid #e2e8f0;color:#475569;}\
        .tk-tab.tk-selected{outline:none;color:#2563eb;border-bottom:2px solid #2563eb;background:#f8fafc;font-weight:600;}\
        .tk-icon{display:flex;align-items:center;justify-content:center;border-radius:999px;background:rgba(148,163,184,0.16);}\
        .tk-icon::before{content:'';width:45%;height:45%;min-width:6px;min-height:6px;max-width:12px;max-height:12px;border-radius:999px;background:rgba(148,163,184,0.58);}\
        .tk-icon.tk-has-icon::before{display:none;}\
        .tk-scroll{border:none;background:transparent;}\
        .tk-dialog,.tk-sheet{background:#ffffff;border:1px solid #cbd5e1;border-radius:14px;box-shadow:0 12px 32px rgba(15,23,42,0.18);}\
        .tk-blocked{background:#e2e8f0;border:1px dashed #94a3b8;border-radius:8px;color:#475569;}
        """

    private let safeLabels: Set<String>
    private let blockedIdentifiers: Set<String>
    private let scrub: TelemetryScrub
    private let ids: ElementIds
    private let unmaskedIdentifiers: ElementIds

    /// `ids` decides which node identifiers reach the recording (`data-tk-id`): a listed constant as is, a template match as
    /// the template, everything else `[masked]` (the default `.none` masks all). Masked ids get no `title`.
    public init(safeLabels: Set<String> = [], blockedIdentifiers: Set<String> = [], scrub: TelemetryScrub = .default,
                ids: ElementIds = .none, unmaskedIdentifiers: ElementIds = .none) {
        self.safeLabels = safeLabels
        self.blockedIdentifiers = blockedIdentifiers
        self.scrub = scrub
        self.ids = ids
        self.unmaskedIdentifiers = unmaskedIdentifiers
    }

    /// Encodes a `Meta` (`type: 4`) event for the viewport and optional screen name.
    public func encodeMeta(timestampMs: Int64, width: Int, height: Int, screenName: String?) -> RrwebEvent {
        let cleanScreen = sanitizeScreenName(screenName)
        let href = cleanScreen.map { "app://\($0)" } ?? "app://main"
        return RrwebEvent(type: 4, timestamp: timestampMs, data: .meta(href: href, width: max(0, width), height: max(0, height)))
    }

    /// Encodes a `FullSnapshot` (`type: 2`) event for `snapshot`.
    /// `theme` (the resolved one) defaults to `snapshot.theme`, then light.
    public func encodeFullSnapshot(_ snapshot: WireframeSnapshot, theme: ReplayTheme? = nil) -> EncodedSnapshot {
        let theme = theme ?? snapshot.theme ?? .light
        let canvas = theme == .dark ? "#111217" : "#f1f5f9"
        var nextID = 7
        var nodeIDMap: [Int: Int] = [:]
        let childNodes = snapshot.roots.map { encodeNode($0, nextID: &nextID, nodeIDMap: &nodeIDMap) }

        let bodyID = 6
        let bodyStyle = "margin:0;padding:0;width:\(snapshot.viewportWidth)px;height:\(snapshot.viewportHeight)px;position:relative;overflow:hidden;background:\(canvas);"
        let body = RrwebNode.element(id: bodyID, tagName: "body", attributes: ["style": bodyStyle, "data-tk-theme": theme.rawValue], childNodes: childNodes)
        let style = RrwebNode.element(id: 5, tagName: "style", attributes: ["_cssText": Self.stylesheet])
        let head = RrwebNode.element(id: 4, tagName: "head", childNodes: [style])
        let html = RrwebNode.element(id: 3, tagName: "html", childNodes: [head, body])
        let docType = RrwebNode.documentType(id: 2)
        let document = RrwebNode.document(id: 1, childNodes: [docType, html])

        let event = RrwebEvent(type: 2, timestamp: snapshot.timestampMs, data: .fullSnapshot(node: document, initialOffset: .init(top: 0, left: 0)))
        return EncodedSnapshot(event: event, nodeIDMap: nodeIDMap, bodyNodeID: bodyID)
    }

    /// Encodes a touch event into standard `rrweb` `MouseInteraction` (`type: 3`, `source: 2`) events (`TouchStart`, `Click`, `TouchEnd`).
    public func encodeTouch(_ touch: WireframeTouch, nodeIDMap: [Int: Int] = [:], fallbackNodeID: Int = -1) -> [RrwebEvent] {
        let domID = touch.targetNodeID.flatMap { nodeIDMap[$0] } ?? fallbackNodeID
        return [
            RrwebEvent(type: 3, timestamp: touch.timestampMs,
                       data: .mouseInteraction(source: 2, type: 7, id: domID, x: touch.x, y: touch.y, pointerType: 2)),
            RrwebEvent(type: 3, timestamp: touch.timestampMs,
                       data: .mouseInteraction(source: 2, type: 2, id: domID, x: touch.x, y: touch.y, pointerType: 2)),
            RrwebEvent(type: 3, timestamp: touch.timestampMs,
                       data: .mouseInteraction(source: 2, type: 9, id: domID, x: touch.x, y: touch.y, pointerType: 2)),
        ]
    }

    /// Encodes a finger's event into the standard `rrweb` one (`TouchStart`, `TouchEnd`, `TouchCancel`, `Click` or `TouchMove`)
    /// plus `pointer`, the finger's number. Nil for a path without points.
    public func encodePointer(_ event: WireframePointerEvent, nodeID: Int) -> RrwebEvent? {
        guard let point = event.points.last else { return nil }
        let round = { (value: Double) in (value * 10).rounded() / 10 }
        let type: Int
        switch event.action {
        case .move:
            let positions = event.points.map {
                RrwebEvent.TouchPosition(x: round($0.x), y: round($0.y), id: nodeID, timeOffset: $0.timestampMs - point.timestampMs)
            }
            return RrwebEvent(type: 3, timestamp: point.timestampMs, data: .touchMove(positions: positions, pointer: event.pointer))
        case .start: type = 7
        case .click: type = 2
        case .end: type = 9
        case .cancel: type = 10
        }
        return RrwebEvent(type: 3, timestamp: point.timestampMs,
                          data: .touch(type: type, id: nodeID, x: round(point.x), y: round(point.y), pointer: event.pointer))
    }

    /// Encodes an array of `RrwebEvent`s to UTF-8 JSON bytes.
    public static func serialize(_ events: [RrwebEvent]) throws -> Data {
        try JSONEncoder().encode(events)
    }

    private func encodeNode(_ node: WireframeNode, nextID: inout Int, nodeIDMap: inout [Int: Int]) -> RrwebNode {
        let domID = nextID
        nextID += 1
        nodeIDMap[node.id] = domID

        let scrubbedIdentifier = sanitizeIdentifier(node.identifier)
        let isBlocked = node.blocked || node.role == .image || node.role == .video || node.role == .webview
            || (node.identifier.map { blockedIdentifiers.contains($0) } ?? false)
            || (scrubbedIdentifier.map { blockedIdentifiers.contains($0) } ?? false)

        let widthPx = "\(Self.formatPx(node.rect.width))px"
        let heightPx = "\(Self.formatPx(node.rect.height))px"
        let style = inlineStyle(for: node, widthPx: widthPx, heightPx: heightPx)

        var attributes: [String: String] = [
            "class": cssClasses(for: node, blocked: isBlocked),
            "style": style,
        ]
        if let emitted = emittedIdentifier(node.identifier) {
            attributes["data-tk-id"] = emitted
            if emitted != ElementIds.masked { attributes["title"] = emitted }
        }
        if !isBlocked, let icon = Self.sanitizeIcon(node.icon) {
            attributes["data-tk-icon"] = icon
        }

        if isBlocked {
            attributes["rr_width"] = widthPx
            attributes["rr_height"] = heightPx
            return RrwebNode.element(id: domID, tagName: "div", attributes: attributes, childNodes: [])
        }

        if node.role == .icon {
            return RrwebNode.element(id: domID, tagName: "div", attributes: attributes, childNodes: [])
        }

        if node.role == .input {
            let textID = nextID
            nextID += 1
            return RrwebNode.element(id: domID, tagName: "div", attributes: attributes,
                                     childNodes: [RrwebNode.text(id: textID, content: Self.inputMask)])
        }

        var children: [RrwebNode] = []
        if let renderedText = resolveText(for: node) {
            let textID = nextID
            nextID += 1
            children.append(RrwebNode.text(id: textID, content: renderedText))
        }
        for child in node.children {
            children.append(encodeNode(child, nextID: &nextID, nodeIDMap: &nodeIDMap))
        }
        return RrwebNode.element(id: domID, tagName: "div", attributes: attributes, childNodes: children)
    }

    private func resolveText(for node: WireframeNode) -> String? {
        if let label = node.label, !label.isEmpty {
            let normalized = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            // capture marks a node unmasked only under a matching identifier; the encoder honors it only when the app configured
            // an allow-list at all (blocked nodes and inputs never reach here)
            let unmasked = node.textUnmasked && unmaskedIdentifiers != .none && unmaskedIdentifiers != .automatic
            if (unmasked || safeLabels.contains(label) || (!normalized.isEmpty && safeLabels.contains(normalized))),
               !ReplayTripwire.containsForbiddenContent(label) {
                return label
            }
            let bucket = WireframeNode.bucketLength(max(node.maskedTextLength, label.count))
            return bucket > 0 ? String(repeating: "*", count: bucket) : nil
        }
        let bucket = WireframeNode.bucketLength(node.maskedTextLength)
        return bucket > 0 ? String(repeating: "*", count: bucket) : nil
    }

    private func cssClasses(for node: WireframeNode, blocked: Bool) -> String {
        var classes = ["tk-node", "tk-\(node.role.rawValue)"]
        if node.style?.isHeading == true { classes.append("tk-heading") }
        if blocked { classes.append("tk-blocked") }
        // a whole row (not just the control) that is a checkbox or radio: the stylesheet draws the control at its left
        if node.role == .checkbox || node.role == .radio, node.rect.width >= 80, node.rect.width >= node.rect.height * 2 { classes.append("tk-row") }
        if node.state.contains(.checked) { classes.append("tk-checked") }
        if node.state.contains(.selected) { classes.append("tk-selected") }
        if node.state.contains(.focused) { classes.append("tk-focused") }
        if node.state.contains(.disabled) { classes.append("tk-disabled") }
        return classes.joined(separator: " ")
    }

    private func inlineStyle(for node: WireframeNode, widthPx: String, heightPx: String) -> String {
        var parts = [
            "position:fixed",
            "left:\(Self.formatPx(node.rect.left))px",
            "top:\(Self.formatPx(node.rect.top))px",
            "width:\(widthPx)",
            "height:\(heightPx)",
            "z-index:\(node.zIndex)",
        ]
        if let style = node.style {
            if let background = Self.sanitizeColor(style.backgroundColor) {
                parts.append("background:\(background)")
            }
            if let width = style.borderWidth, width > 0 {
                let clamped = min(32, max(0, width))
                let borderColor = Self.sanitizeColor(style.borderColor) ?? "#cbd5e1"
                parts.append("border:\(Self.formatPx(clamped))px solid \(borderColor)")
            } else if let borderColor = Self.sanitizeColor(style.borderColor) {
                parts.append("border:1px solid \(borderColor)")
            }
            if let radius = style.cornerRadius, radius > 0 {
                parts.append("border-radius:\(Self.formatPx(min(999, radius)))px")
            }
            if let textColor = Self.sanitizeColor(style.textColor) {
                parts.append("color:\(textColor)")
            }
            if let fontSize = style.fontSize, fontSize > 0 {
                parts.append("font-size:\(Self.formatPx(min(96, max(6, fontSize))))px")
            }
            if let weight = style.fontWeight {
                parts.append("font-weight:\(min(900, max(100, weight)))")
            }
            if let align = Self.sanitizeTextAlign(style.textAlign) {
                parts.append("text-align:\(align)")
                switch align {
                case "left": parts.append("justify-content:flex-start")
                case "right": parts.append("justify-content:flex-end")
                case "center": parts.append("justify-content:center")
                case "justify": parts.append("justify-content:flex-start")
                default: break
                }
            }
        }
        return parts.joined(separator: ";") + ";"
    }

    private static let hexColorPattern = try? NSRegularExpression(pattern: "^#[0-9a-fA-F]{3,8}$")
    private static let rgbColorPattern = try? NSRegularExpression(
        pattern: "^rgba?\\(\\s*\\d{1,3}\\s*,\\s*\\d{1,3}\\s*,\\s*\\d{1,3}(?:\\s*,\\s*(?:0|1|0?\\.\\d+|1\\.0))?\\s*\\)$"
    )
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

    private static func sanitizeColor(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.count <= 32 else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if hexColorPattern?.firstMatch(in: trimmed, range: range) != nil
            || rgbColorPattern?.firstMatch(in: trimmed, range: range) != nil {
            return trimmed
        }
        return nil
    }

    private static func sanitizeTextAlign(_ raw: String?) -> String? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "left", "center", "right", "justify":
            raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        default:
            nil
        }
    }

    /// What may be written to the recording for an identifier: nil without one, else the id policy's answer (the id, a
    /// template or `[masked]`), scrubbed.
    private func emittedIdentifier(_ identifier: String?) -> String? {
        let resolved = ids.resolve(identifier?.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !resolved.isEmpty else { return nil }
        if resolved == ElementIds.masked { return resolved }
        let scrubbed = scrub.text(resolved)
        return ReplayTripwire.containsForbiddenContent(scrubbed) ? ElementIds.masked : String(scrubbed.prefix(128))
    }

    private func sanitizeIdentifier(_ identifier: String?) -> String? {
        guard let identifier, !identifier.isEmpty else { return nil }
        let scrubbed = scrub.text(identifier)
        if ReplayTripwire.containsForbiddenContent(scrubbed) { return TelemetryScrub.redacted }
        return scrubbed
    }

    private func sanitizeScreenName(_ screenName: String?) -> String? {
        guard let screenName, !screenName.isEmpty else { return nil }
        let cleaned = scrub.text(screenName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !ReplayTripwire.containsForbiddenContent(cleaned), ElementIds.looksConstant(cleaned) else { return nil }
        return cleaned
    }

    private static func formatPx(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let clamped = min(100_000, max(-100_000, value))
        let rounded = (clamped * 10).rounded() / 10
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        return String(rounded)
    }
}
