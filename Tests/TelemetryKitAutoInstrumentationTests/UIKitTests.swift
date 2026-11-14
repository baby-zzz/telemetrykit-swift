#if canImport(UIKit)
import Testing
import TelemetryKit
import UIKit
@testable import TelemetryKitAutoInstrumentation

@MainActor
@Suite(.serialized)
struct UIKitTests {
    private func window(with build: (UIView) -> Void) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        build(window.rootViewController!.view)
        return window
    }

    @Test func lifecycleAndInstallAreIdempotent() {
        Lifecycle.install()
        let count = Lifecycle.observerCount
        #expect(count == 2)
        Lifecycle.install()
        TelemetryAutoInstrumentation.install(.init(uncaughtExceptions: false, exitReasons: false))
        TelemetryAutoInstrumentation.install(.init(uncaughtExceptions: false, exitReasons: false))
        #expect(Lifecycle.observerCount == count)
    }

    @Test func tapFindsTheNearestIdentifierAndKind() {
        let button = UIButton(frame: CGRect(x: 10, y: 10, width: 100, height: 40))
        button.accessibilityIdentifier = "save-button"
        let label = UILabel(frame: CGRect(x: 0, y: 0, width: 50, height: 20))
        label.text = "Jane Doe"
        button.addSubview(label)
        let plain = UIView(frame: CGRect(x: 10, y: 100, width: 100, height: 40))
        plain.accessibilityIdentifier = "panel"
        let bare = UIView(frame: CGRect(x: 10, y: 200, width: 100, height: 40))
        let toggle = UISwitch(frame: CGRect(x: 10, y: 300, width: 60, height: 30))
        let w = window { root in [button, plain, bare, toggle].forEach(root.addSubview) }
        #expect(TapObserver.target(in: w, at: CGPoint(x: 20, y: 15)) == TapTarget(id: "save-button", tag: "button", window: "main"))
        #expect(TapObserver.target(in: w, at: CGPoint(x: 20, y: 110)) == TapTarget(id: "panel", tag: "view", window: "main"))
        #expect(TapObserver.target(in: w, at: CGPoint(x: 20, y: 210)) == nil)
        #expect(TapObserver.target(in: w, at: CGPoint(x: 20, y: 310))?.tag == "switch")
    }

    @Test func tapEventIsRecordedWithMaskedIdAndNoText() {
        let telemetry = TestTelemetry(consent: true, remote: .unknown)
        let button = UIButton(frame: CGRect(x: 10, y: 10, width: 100, height: 40))
        button.accessibilityIdentifier = "member-jane@example.com"
        button.setTitle("Jane Doe", for: .normal)
        let w = window { $0.addSubview(button) }
        guard let target = TapObserver.target(in: w, at: CGPoint(x: 20, y: 15)) else { Issue.record("no target"); return }
        Telemetry.event("click", ["element_id": TapIds.automatic.resolve(target.id), "element_tag": target.tag, "element_class": target.window])
        #expect(telemetry.queued.contains("[masked]"))
        #expect(!telemetry.queued.contains("Jane"))
        #expect(!telemetry.queued.contains("example.com"))
    }

    @Test func viewControllersAreFilteredAndNamed() {
        final class DetailViewController: UIViewController {}
        #expect(ViewObserver.name(for: DetailViewController()) == "DetailViewController")
        #expect(ViewObserver.name(for: UINavigationController()) == nil)
        #expect(ViewObserver.name(for: UITabBarController()) == nil)
        #expect(ViewObserver.name(for: UIAlertController()) == nil)
        let parent = DetailViewController()
        let child = DetailViewController()
        parent.addChild(child)
        #expect(ViewObserver.name(for: child) == nil)
        let nav = UINavigationController(rootViewController: DetailViewController())
        #expect(ViewObserver.name(for: nav.viewControllers[0]) == "DetailViewController")
        #expect(ViewObserver.isSystemClass(UIViewController.self))
        #expect(!ViewObserver.isSystemClass(DetailViewController.self))
    }
}
#endif
