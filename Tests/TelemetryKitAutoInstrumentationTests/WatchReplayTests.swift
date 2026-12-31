import Foundation
import Testing
@testable import TelemetryKit
@testable import TelemetryKitAutoInstrumentation

/// The platform-free half of the watchOS capture
struct WatchReplayTests {
    private func configuration(blocked: Set<String> = [], unmasked: ElementIds = .none) -> ReplayConfiguration {
        ReplayConfiguration(ingestURL: URL(string: "https://replay.example/ingest")!, accessTokenProvider: { "t" },
                            safeLabels: ["Dismiss", "On duty"], blockedIdentifiers: blocked, unmaskedIdentifiers: unmasked)
    }

    private func placed(_ mark: WatchReplayMark, _ rect: (Double, Double, Double, Double), order: Int = 0) -> WatchReplayBuilder.Placed {
        .init(mark: mark, rect: WireframeRect(left: rect.0, top: rect.1, width: rect.2, height: rect.3), order: order)
    }

    private func nodes(_ placed: [WatchReplayBuilder.Placed], _ configuration: ReplayConfiguration) throws -> [WireframeNode] {
        let snapshot = try #require(WatchReplayBuilder.snapshot(of: placed, width: 198, height: 242, background: "#000000",
                                                                timestampMs: 1, configuration: configuration))
        func flat(_ nodes: [WireframeNode]) -> [WireframeNode] { nodes + nodes.flatMap { flat($0.children) } }
        #expect(snapshot.viewportWidth == 198 && snapshot.viewportHeight == 242)
        #expect(snapshot.theme == .dark)
        return flat(snapshot.roots)
    }

    @Test func aSafeLabelIsShownAndAnyOtherTextIsABar() throws {
        let all = try nodes([
            placed(WatchReplayMark(role: .button, id: "dismiss", text: "Dismiss"), (10, 100, 178, 60)),
            placed(WatchReplayMark(role: .text, id: "who", text: "Anna"), (10, 20, 178, 20), order: 1),
        ], configuration())
        #expect(all.first { $0.identifier == "dismiss" }?.label == "Dismiss")
        let name = try #require(all.first { $0.identifier == "who" })
        #expect(name.label == nil && name.maskedTextLength == 4)
    }

    @Test func aViewInsideAnotherIsItsChildAndTheScreenIsTheRoot() throws {
        let snapshot = try #require(WatchReplayBuilder.snapshot(of: [
            placed(WatchReplayMark(role: .text, text: "On duty"), (20, 110, 100, 20), order: 1),
            placed(WatchReplayMark(role: .button, id: "arm"), (10, 100, 178, 60)),
        ], width: 198, height: 242, background: "#000000", timestampMs: 1, configuration: configuration()))
        #expect(snapshot.roots.count == 1)
        #expect(snapshot.roots[0].style?.backgroundColor == "#000000")
        #expect(snapshot.roots[0].children.map(\.identifier) == ["arm"])
        #expect(snapshot.roots[0].children[0].children.map(\.label) == ["On duty"])
    }

    @Test func picturesVideoAndBlockedIdsHaveNoTextOrIcon() throws {
        let all = try nodes([
            placed(WatchReplayMark(role: .video, id: "live", icon: "play", text: "Dismiss"), (0, 0, 198, 100)),
            placed(WatchReplayMark(role: .text, id: "bedtime", text: "On duty"), (0, 120, 198, 20), order: 1),
        ], configuration(blocked: ["bedtime"]))
        for id in ["live", "bedtime"] {
            let node = try #require(all.first { $0.identifier == id })
            #expect(node.blocked && node.label == nil && node.icon == nil && node.maskedTextLength == 0)
        }
    }

    @Test func aTitleAboveStaysOverARowThatAppearedLater() throws {
        let all = try nodes([
            placed(WatchReplayMark(role: .text, id: "title", text: "On duty", above: true), (100, 30, 60, 20)),
            placed(WatchReplayMark(role: .button, id: "row"), (2, 45, 194, 44), order: 7),
        ], configuration())
        let title = try #require(all.first { $0.identifier == "title" })
        let row = try #require(all.first { $0.identifier == "row" })
        #expect(title.zIndex > row.zIndex)
    }

    @Test func theTextAndCornersOfAShrunkViewShrinkWithIt() throws {
        var item = placed(WatchReplayMark(role: .button, id: "arm", text: "On duty", style: WireframeStyle(cornerRadius: 22, fontSize: 16, fontWeight: 500)),
                          (40, 100, 89, 26))
        #expect(try nodes([item], configuration()).first { $0.identifier == "arm" }?.style?.fontSize == 16)
        item.scale = 0.5
        let style = try #require(try nodes([item], configuration()).first { $0.identifier == "arm" }?.style)
        #expect(style.fontSize == 8 && style.cornerRadius == 11 && style.fontWeight == 500)
        item.scale = 0
        #expect(try nodes([item], configuration()).first { $0.identifier == "arm" }?.style?.fontSize == 16)
    }

    @Test func aTextShrunkToFitIsAsSmallAsItsLine() throws {
        func size(_ height: Double) throws -> Double? {
            try nodes([placed(WatchReplayMark(role: .text, id: "line", text: "On duty", style: WireframeStyle(fontSize: 14)), (10, 100, 80, height))],
                      configuration()).first { $0.identifier == "line" }?.style?.fontSize
        }
        #expect(try size(17) == 14)
        #expect(try size(34) == 14)
        #expect(try size(12.5) == 10)
    }

    @Test func aLogoInsideASpinnerIsKeptBesideIt() throws {
        let snapshot = try #require(WatchReplayBuilder.snapshot(of: [
            placed(WatchReplayMark(role: .icon, icon: "spinner"), (70, 60, 62, 62)),
            placed(WatchReplayMark(role: .icon, id: "logo"), (81, 71, 40, 40), order: 1),
        ], width: 198, height: 242, background: "#000000", timestampMs: 1, configuration: configuration()))
        #expect(snapshot.roots[0].children.map(\.identifier) == [nil, "logo"])
    }

    @Test func whatIsScrolledOffTheScreenIsLeftOut() throws {
        let all = try nodes([placed(WatchReplayMark(role: .button, id: "below"), (10, 260, 178, 40))], configuration())
        #expect(all.count == 1)
        #expect(WatchReplayBuilder.snapshot(of: [], width: 0, height: 0, background: nil, timestampMs: 1, configuration: configuration()) == nil)
    }

    @Test func inputTextIsNeverRecorded() throws {
        let all = try nodes([placed(WatchReplayMark(role: .input, id: "code", text: "Dismiss"), (10, 10, 100, 30))],
                            configuration(unmasked: .allowList(literals: ["code"])))
        let input = try #require(all.first { $0.identifier == "code" })
        #expect(input.label == nil && input.maskedTextLength == 0)
    }

    @Test func anOpenScreenHidesEverythingBeneathIt() throws {
        let (list, live) = (UUID(), UUID())
        // As recorded: "View" of the camera list lies inside the live view, and "Close" came before the screen it is on
        let all: [WatchReplayBuilder.Placed] = [
            .init(mark: WatchReplayMark(role: .button, id: "view"), rect: WireframeRect(left: 6, top: 127, width: 143, height: 45), order: 1, screen: list),
            .init(mark: WatchReplayMark(role: .button, id: "close"), rect: WireframeRect(left: 59, top: 156, width: 44, height: 36), order: 2, screen: live),
            .init(mark: WatchReplayMark(role: .text, id: "loose"), rect: WireframeRect(left: 0, top: 0, width: 50, height: 20), order: 3),
        ]
        var screens = WatchReplayBuilder.Screens()
        func shown() -> [String?] { screens.visible(all).map(\.mark.id) }
        #expect(shown() == ["view", "close", "loose"], "no screen declared: as before")
        screens.appeared(list, background: nil)
        #expect(shown() == ["view"])
        screens.appeared(live, background: "#000000")
        #expect(shown() == ["close"])
        #expect(try nodes(screens.visible(all), configuration()).compactMap(\.identifier) == ["close"])
        screens.disappeared(live)
        #expect(shown() == ["view"])
        // A pushed page: the one beneath goes and comes back before the page has gone
        screens.appeared(live, background: nil)
        screens.disappeared(list)
        screens.appeared(list, background: nil)
        #expect(shown() == ["view"])
        screens.disappeared(live)
        #expect(shown() == ["view"])
    }
}
