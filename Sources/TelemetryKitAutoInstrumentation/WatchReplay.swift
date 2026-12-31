import Foundation
import TelemetryKit

/// What a watchOS view declared for the replay. watchOS has no view tree to read, so the app says what a view is; a view
/// that is not declared is not recorded at all.
struct WatchReplayMark: Equatable, Sendable {
    var role: WireframeRole = .container
    var id: String?
    var blocked = false
    var icon: String?
    var checked: Bool?
    var text: String?
    var style: WireframeStyle?
    /// Drawn over everything else of its screen
    var above = false
}

/// Platform-free half of the watchOS capture (tested on macOS): the marks on screen become one snapshot.
enum WatchReplayBuilder {
    struct Placed: Equatable, Sendable {
        var mark: WatchReplayMark
        var rect: WireframeRect
        /// Order of appearance: a later view of the same size lies above
        var order: Int
        /// The screen it is on (`telemetryReplayOccludes`); nil: on none that was declared
        var screen: UUID?
        /// How large it is drawn, against how it was laid out: a page that opens and a row at the screen's edge are shrunk
        var scale = 1.0
    }

    /// The screens that are open, the last one on top. Each hides everything that is not on it: a covered view keeps its
    /// place in the app, and size or order cannot tell it from a view of the screen above.
    struct Screens: Equatable, Sendable {
        private(set) var open: [(id: UUID, background: String?)] = []

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.open.map(\.id) == rhs.open.map(\.id) }

        /// Also when it comes back after a screen above it was closed
        mutating func appeared(_ id: UUID, background: String?) {
            open.removeAll { $0.id == id }
            open.append((id, background))
        }

        mutating func disappeared(_ id: UUID) { open.removeAll { $0.id == id } }

        func visible(_ placed: [Placed]) -> [Placed] {
            guard let top = open.last else { return placed }
            return placed.filter { $0.screen == top.id }
        }
    }

    static func snapshot(of placed: [Placed], width: Double, height: Double, background: String?, timestampMs: Int64,
                         configuration: ReplayConfiguration) -> WireframeSnapshot? {
        guard width > 0, height > 0 else { return nil }
        let screen = WireframeRect(left: 0, top: 0, width: width, height: height)
        let entries = stacked(placed).compactMap { item in
            entry(item, screen: screen, configuration: configuration)
        }
        var nextID = 2
        let canvas = WireframeNode(id: 1, role: .container, rect: screen, style: WireframeStyle(backgroundColor: background),
                                   children: ReplayMarkerTree.buildNodes(from: entries, nextID: &nextID))
        return WireframeSnapshot(timestampMs: timestampMs, viewportWidth: Int(width.rounded()), viewportHeight: Int(height.rounded()),
                                 roots: [canvas], theme: .dark)
    }

    /// Bottom to top. A list's rows appear while it is scrolled, so a title they pass beneath cannot go by the order of appearance
    private static func stacked(_ placed: [Placed]) -> [Placed] {
        let highest = placed.map(\.order).max() ?? 0
        return placed.map { item in
            guard item.mark.above else { return item }
            var item = item
            item.order += highest + 1
            return item
        }.sorted { $0.order < $1.order }
    }

    private static func entry(_ item: Placed, screen: WireframeRect, configuration: ReplayConfiguration) -> ReplayMarkerEntry? {
        let rect = item.rect
        guard rect.width > 0, rect.height > 0, rect.right > 0, rect.bottom > 0, rect.left < screen.width, rect.top < screen.height else { return nil }
        let mark = item.mark
        let id = mark.id.flatMap { $0.isEmpty ? nil : TelemetryScrub.default.text($0) }
        // Pictures and video are never recorded, whatever the app declared
        let blocked = mark.blocked || [.image, .video, .webview].contains(mark.role) || configuration.blockedIdentifiers.contains(mark.id ?? "")
        var entry = ReplayMarkerEntry(markerID: item.order, role: mark.role, rect: rect, identifier: id, blocked: blocked,
                                      icon: blocked ? nil : mark.icon.flatMap(iconKey), zIndex: item.order, checked: mark.checked)
        entry.style = mark.style.map { scaled($0, by: item.scale) }
        // A line is about 1.25 times as high as its text: a lower one was shrunk to fit (`minimumScaleFactor`)
        if mark.role == .text, let size = entry.style?.fontSize, rect.height < size { entry.style?.fontSize = rect.height / 1.25 }
        if !blocked, mark.role != .input, let text = mark.text {
            let found = ReplayText.classify(text, safeLabels: configuration.safeLabels, unmasked: configuration.unmaskedIdentifiers.matches(id))
            entry.label = found.label
            entry.maskedTextLength = found.maskedLength
            entry.textUnmasked = found.unmasked
        }
        return entry
    }

    /// Texts, corners and borders shrink with the view
    private static func scaled(_ style: WireframeStyle, by scale: Double) -> WireframeStyle {
        guard scale.isFinite, scale > 0, abs(scale - 1) > 0.01 else { return style }
        var style = style
        style.fontSize = style.fontSize.map { $0 * scale }
        style.cornerRadius = style.cornerRadius.map { $0 * scale }
        style.borderWidth = style.borderWidth.map { $0 * scale }
        return style
    }

    private static func iconKey(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = key.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-" }
        return (1...32).contains(key.count) && allowed ? key : nil
    }
}

/// The one decision about a text: shown when it is a safe label (or under an unmasked id), else only its bucketed length.
enum ReplayText {
    static func classify(_ rawText: String, safeLabels: Set<String>, unmasked: Bool = false) -> (label: String?, maskedLength: Int, unmasked: Bool) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, 0, false) }
        if safeLabels.contains(rawText) { return (rawText, 0, false) }
        let normalized = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !normalized.isEmpty, safeLabels.contains(normalized) { return (normalized, 0, false) }
        if unmasked, !normalized.isEmpty { return (normalized, 0, true) }
        return (nil, WireframeNode.bucketLength(rawText.count), false)
    }
}

#if os(watchOS)
import SwiftUI
import WatchKit

/// The declared views that are on screen now, with their frames.
@MainActor
enum WatchReplay {
    private static var placed: [UUID: WatchReplayBuilder.Placed] = [:]
    private static var nextOrder = 0
    private static var screens = WatchReplayBuilder.Screens()

    static func install() { ReplayCaptureCoordinator.install() }

    static func update(_ key: UUID, mark: WatchReplayMark, frame: CGRect, scale: Double, screen: UUID?) {
        let rect = WireframeRect(left: frame.minX, top: frame.minY, width: frame.width, height: frame.height)
        let order = placed[key]?.order ?? nextOrder
        if placed[key] == nil { nextOrder += 1 }
        let new = WatchReplayBuilder.Placed(mark: mark, rect: rect, order: order, screen: screen, scale: scale)
        guard placed[key] != new else { return }
        placed[key] = new
        ReplayCaptureCoordinator.scheduleCapture()
    }

    static func remove(_ key: UUID) {
        guard placed.removeValue(forKey: key) != nil else { return }
        ReplayCaptureCoordinator.scheduleCapture()
    }

    static func screenAppeared(_ id: UUID, background: String?) {
        screens.appeared(id, background: background)
        ReplayCaptureCoordinator.scheduleCapture()
    }

    static func screenDisappeared(_ id: UUID) {
        screens.disappeared(id)
        ReplayCaptureCoordinator.scheduleCapture()
    }

    static func snapshot(configuration: ReplayConfiguration) -> WireframeSnapshot? {
        let bounds = WKInterfaceDevice.current().screenBounds
        return WatchReplayBuilder.snapshot(of: screens.visible(Array(placed.values)), width: bounds.width, height: bounds.height,
                                           background: screens.open.last?.background ?? "#000000",
                                           timestampMs: Int64((Date().timeIntervalSince1970 * 1000).rounded()), configuration: configuration)
    }

    /// The middle of the view declared with `id`, for the touch of a tap on it
    static func centre(of id: String) -> CGPoint? {
        screens.visible(Array(placed.values)).first { $0.mark.id == id }.map { CGPoint(x: $0.rect.left + $0.rect.width / 2, y: $0.rect.top + $0.rect.height / 2) }
    }
}

/// An object, not its id: with a plain value in the environment around a view that declares `navigationDestination`s, a pushed
/// page made SwiftUI (watchOS 27) update the stack without end
private final class WatchReplayScreenToken: Sendable {
    let id = UUID()
}

private struct WatchReplayScreenKey: EnvironmentKey {
    static let defaultValue: WatchReplayScreenToken? = nil
}

private extension EnvironmentValues {
    var watchReplayScreen: WatchReplayScreenToken? {
        get { self[WatchReplayScreenKey.self] }
        set { self[WatchReplayScreenKey.self] = newValue }
    }
}

private struct WatchReplayScreenModifier: ViewModifier {
    let background: String?
    @State private var token = WatchReplayScreenToken()

    func body(content: Content) -> some View {
        content
            .environment(\.watchReplayScreen, token)
            .onAppear { WatchReplay.screenAppeared(token.id, background: background) }
            .onDisappear { WatchReplay.screenDisappeared(token.id) }
    }

    static func hex(_ color: Color) -> String? {
        var (red, green, blue, alpha) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        return "#" + [red, green, blue].map { String(format: "%02x", Int((min(max($0, 0), 1) * 255).rounded())) }.joined()
    }
}

private struct WatchReplayPlace: Equatable, Sendable {
    let frame: CGRect
    let laidOut: CGSize

    var scale: Double { laidOut.height > 0 ? frame.height / laidOut.height : 1 }
}

private struct WatchReplayModifier: ViewModifier {
    let mark: WatchReplayMark
    @State private var key = UUID()
    @State private var placed: WatchReplayPlace?
    @Environment(\.watchReplayScreen) private var screen

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: WatchReplayPlace.self) { WatchReplayPlace(frame: $0.frame(in: .global), laidOut: $0.size) } action: { new in
                placed = new
                update(mark)
            }
            .onChange(of: mark) { _, new in update(new) }
            .onAppear { update(mark) }
            .onDisappear { WatchReplay.remove(key) }
    }

    private func update(_ mark: WatchReplayMark) {
        guard let placed else { return }
        WatchReplay.update(key, mark: mark, frame: placed.frame, scale: placed.scale, screen: screen?.id)
    }
}

public extension View {
    /// Declares this view a screen of its own: while it is open, the replay shows only the views declared inside it, on
    /// `background`, and none of a screen beneath it. Put it on every screen, pushed page, sheet and cover, not on a part of
    /// one. (watchOS keeps covered views in place, so without it they would show through.)
    func telemetryReplayOccludes(_ background: Color = .black) -> some View {
        modifier(WatchReplayScreenModifier(background: WatchReplayScreenModifier.hex(background)))
    }

    /// Declares this view for session replay wireframes. On watchOS only declared views are recorded.
    func telemetryReplay(_ role: WireframeRole = .container, id: String? = nil, blocked: Bool = false, icon: String? = nil,
                         checked: Bool? = nil) -> some View {
        modifier(WatchReplayModifier(mark: WatchReplayMark(role: role, id: id, blocked: blocked, icon: icon, checked: checked)))
    }

    /// Declares this view with its text and look. The text is recorded only when it is one of `ReplayConfiguration.safeLabels`
    /// (or `id` is unmasked); otherwise the replay shows a bar.
    /// `above`: drawn over the screen's other views, for a title or a button that a list scrolls beneath.
    func telemetryReplay(_ role: WireframeRole = .text, id: String? = nil, blocked: Bool = false, icon: String? = nil,
                         checked: Bool? = nil, text: String?, style: WireframeStyle? = nil, above: Bool = false) -> some View {
        modifier(WatchReplayModifier(mark: WatchReplayMark(role: role, id: id, blocked: blocked, icon: icon, checked: checked,
                                                           text: text, style: style, above: above)))
    }
}

/// App active / background on the watch, forwarded to the core. Registers once.
@MainActor
enum WatchLifecycle {
    private static var tokens: [any NSObjectProtocol] = []

    static func install() {
        guard tokens.isEmpty else { return }
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: WKApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Telemetry.applicationDidBecomeActive()
        })
        tokens.append(center.addObserver(forName: WKApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                ReplayCaptureCoordinator.capturePendingNow()
                Telemetry.applicationDidEnterBackground()
            }
        })
        if WKApplication.shared().applicationState == .active { Telemetry.applicationDidBecomeActive() }
    }
}
#endif
