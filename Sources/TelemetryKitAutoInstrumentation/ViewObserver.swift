#if canImport(UIKit) && !os(watchOS)
import Foundation
import ObjectiveC
import UIKit

/// Screen views: a one-time exchange of `UIViewController.viewDidAppear(_:)` that observes the appearing controller and
/// always calls the original. Container controllers (navigation, tab, split, page, alert, input), controllers embedded
/// in another controller, system classes and generic hosting controllers without a plain root type are skipped; a
/// `UIHostingController<ContentView>` is named `ContentView`. SwiftUI apps name their screens with `TelemetryViews.changed(_:)`,
/// which switches the automatic names off.
@MainActor
enum ViewObserver {
    private static var installed = false
    private static var recordScreenViews = true
    private static var replayEnabled = false

    static func install(recordScreenViews: Bool = true, sessionReplay: Bool = false) {
        if !installed {
            self.recordScreenViews = recordScreenViews
            replayEnabled = sessionReplay
        } else {
            self.recordScreenViews = self.recordScreenViews || recordScreenViews
            replayEnabled = replayEnabled || sessionReplay
        }
        guard !installed else { return }
        guard let original = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.viewDidAppear(_:))),
              let replacement = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.tk_viewDidAppear(_:))) else { return }
        installed = true
        method_exchangeImplementations(original, replacement)
    }

    static func name(for controller: UIViewController) -> String? {
        if controller is UINavigationController || controller is UITabBarController || controller is UISplitViewController
            || controller is UIPageViewController || controller is UIAlertController || controller is UIInputViewController { return nil }
        if let parent = controller.parent, !isContainer(parent) { return nil }
        if isSystemClass(type(of: controller)), !String(describing: type(of: controller)).hasPrefix(ViewNames.hostingPrefix) { return nil }
        return ViewNames.name(forTypeName: String(describing: type(of: controller)))
    }

    private static func isContainer(_ controller: UIViewController) -> Bool {
        controller is UINavigationController || controller is UITabBarController || controller is UISplitViewController || controller is UIPageViewController
    }

    static func isSystemClass(_ type: AnyClass) -> Bool {
        let path = Bundle(for: type).bundlePath
        return path.contains("/System/Library/") || path.contains("/usr/lib/")
    }

    static func appeared(_ controller: UIViewController) {
        if recordScreenViews, let name = name(for: controller) {
            TelemetryViews.changedAutomatically(name)
        }
        if replayEnabled {
            ReplayCaptureCoordinator.scheduleCapture()
        }
    }
}

extension UIViewController {
    /// After the exchange this is `viewDidAppear(_:)`'s body: it calls the original, then observes
    @objc fileprivate func tk_viewDidAppear(_ animated: Bool) {
        tk_viewDidAppear(animated)
        ViewObserver.appeared(self)
    }
}
#endif
