#if canImport(UIKit) && !os(watchOS)
import Foundation
import TelemetryKit
import UIKit

/// App active / background from UIApplication's notifications (they fire for scene-based apps too), forwarded to the core's
/// `applicationDidBecomeActive()` / `applicationDidEnterBackground()`. Registers once.
@MainActor
enum Lifecycle {
    private static var tokens: [any NSObjectProtocol] = []

    static var observerCount: Int { tokens.count }

    static func install() {
        guard tokens.isEmpty else { return }
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Telemetry.applicationDidBecomeActive()
        })
        tokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                ReplayCaptureCoordinator.capturePendingNow()
                Telemetry.applicationDidEnterBackground()
            }
        })
        // Installed after the app became active (the usual place for the call): count this foreground too
        if UIApplication.shared.applicationState == .active { Telemetry.applicationDidBecomeActive() }
    }
}
#endif
