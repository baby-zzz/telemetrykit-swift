import Foundation
import Testing
import TelemetryKit
#if canImport(UIKit)
import UIKit
@testable import TelemetryKitAutoInstrumentation

@Suite(.serialized)
@MainActor
struct ReplayOcclusionTests {
    private func makeWindow() -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.isHidden = false
        return window
    }

    private func label(_ id: String, _ frame: CGRect) -> UILabel {
        let view = UILabel(frame: frame)
        view.text = "x"
        view.accessibilityIdentifier = id
        return view
    }

    private func flatten(_ roots: [WireframeNode]) -> [WireframeNode] {
        roots.flatMap { [$0] + flatten($0.children) }
    }

    private func highestPageZ(_ nodes: [WireframeNode]) throws -> Int {
        let zs = nodes.filter { $0.identifier?.hasPrefix("page-") == true }.map(\.zIndex)
        return try #require(zs.max())
    }

    private func page(_ window: UIWindow) -> UIView {
        let page = UIView(frame: window.bounds)
        page.backgroundColor = .white
        page.addSubview(label("page-1", CGRect(x: 10, y: 10, width: 100, height: 20)))
        page.addSubview(label("page-2", CGRect(x: 10, y: 40, width: 100, height: 20)))
        return page
    }

    @Test func overlayAddedLaterIsStackedAbovePageBeneath() throws {
        let window = makeWindow()
        window.addSubview(page(window))
        let overlay = UIView(frame: window.bounds)
        overlay.backgroundColor = .black
        overlay.addSubview(label("shield-logo", CGRect(x: 100, y: 200, width: 100, height: 40)))
        overlay.addSubview(label("shield-spinner", CGRect(x: 100, y: 260, width: 40, height: 40)))
        window.addSubview(overlay)

        let nodes = flatten(try #require(WireframeCapture.capture(windows: [window], timestampMs: 1)).roots)
        let pageZ = nodes.filter { $0.identifier?.hasPrefix("page-") == true }.map(\.zIndex)
        let shieldZ = nodes.filter { $0.identifier?.hasPrefix("shield-") == true }.map(\.zIndex)
        #expect(pageZ.count == 2)
        #expect(shieldZ.count == 2)
        let lowestShield = try #require(shieldZ.min())
        let highestPage = try #require(pageZ.max())
        #expect(lowestShield > highestPage)
    }

    @Test func zPositionLiftsAViewAboveLaterSiblings() throws {
        let window = makeWindow()
        let lifted = label("lifted", CGRect(x: 0, y: 0, width: 50, height: 20))
        lifted.layer.zPosition = 5
        window.addSubview(lifted)
        window.addSubview(label("plain", CGRect(x: 0, y: 30, width: 50, height: 20)))
        let nodes = flatten(try #require(WireframeCapture.capture(windows: [window], timestampMs: 1)).roots)
        let liftedZ = try #require(nodes.first { $0.identifier == "lifted" }).zIndex
        let plainZ = try #require(nodes.first { $0.identifier == "plain" }).zIndex
        #expect(liftedZ > plainZ)
    }

    @Test func uiKitOccludesDeclarationGivesAnOpaqueContainerAboveThePage() throws {
        let window = makeWindow()
        window.addSubview(page(window))
        let shield = UIView(frame: window.bounds)
        shield.accessibilityIdentifier = "shield"
        shield.telemetryReplayOccludes(UIColor(red: 0.18, green: 0.02, blue: 0.24, alpha: 0.4))
        shield.addSubview(label("shield-logo", CGRect(x: 100, y: 200, width: 100, height: 40)))
        window.addSubview(shield)

        let nodes = flatten(try #require(WireframeCapture.capture(windows: [window], timestampMs: 1)).roots)
        let node = try #require(nodes.first { $0.identifier == "shield" })
        #expect(node.role == .container)
        #expect(node.rect == WireframeRect(left: 0, top: 0, width: 320, height: 640))
        #expect(node.style?.backgroundColor == "#2e053d")
        let pageZ = try highestPageZ(nodes)
        #expect(node.zIndex > pageZ)
        let logo = try #require(nodes.first { $0.identifier == "shield-logo" })
        #expect(logo.zIndex > node.zIndex)

        shield.telemetryReplayOccludes(nil)
        #expect(shield.replayOcclusionColor == nil)
    }

    #if canImport(SwiftUI)
    @Test func swiftUIMarkerDrawsAnOpaqueLayerInDrawOrder() throws {
        let window = makeWindow()
        window.addSubview(page(window))
        let marker = ReplayMarkerView(frame: window.bounds)
        marker.occludesColor = UIColor(red: 1, green: 0, blue: 0, alpha: 1)
        window.addSubview(marker)
        window.addSubview(label("above", CGRect(x: 10, y: 10, width: 100, height: 20)))
        defer { marker.removeFromSuperview() }

        let nodes = flatten(try #require(WireframeCapture.capture(windows: [window], timestampMs: 1)).roots)
        let occluders = nodes.filter { $0.style?.backgroundColor == "#ff0000" && $0.rect.width == 320 && $0.role == .container }
        #expect(occluders.count == 1)
        let occluder = try #require(occluders.first)
        let pageZ = try highestPageZ(nodes)
        #expect(occluder.zIndex > pageZ)
        #expect(try #require(nodes.first { $0.identifier == "above" }).zIndex > occluder.zIndex)
    }

    @Test func markersStackInDrawOrderNotRegistrationOrder() throws {
        let window = makeWindow()
        let second = ReplayMarkerView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        second.identifier = "second"
        window.addSubview(second)
        let first = ReplayMarkerView(frame: CGRect(x: 60, y: 0, width: 50, height: 50))
        first.identifier = "first"
        window.insertSubview(first, at: 0)
        defer {
            first.removeFromSuperview()
            second.removeFromSuperview()
        }
        let entries = ReplayMarkerRegistry.entries(in: window, excluding: [])
        let firstZ = try #require(entries.first { $0.identifier == "first" }).zIndex
        let secondZ = try #require(entries.first { $0.identifier == "second" }).zIndex
        #expect(secondZ > firstZ)
    }
    #endif
}
#endif
