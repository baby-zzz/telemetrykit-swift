import Foundation
import os
import TelemetryKit

/// Screen views. `changed(_:)` names the screen in view (every later item carries it as Faro `meta.view.name`) and
/// records one `view_changed` event when the name differs from the last one, so a screen that is redrawn or
/// re-appeared counts once. The event has no attributes: the view is in `meta`.
///
/// Names must be constants from your own enumeration ("monitor", "settings"), never data (a camera name, an id, an
/// e-mail): they are not scrubbed. **Precedence:** once the app has called `changed(_:)`, the automatic view-controller
/// names stop (SwiftUI apps name their screens; the two never fight).
public enum TelemetryViews {
    private struct State {
        var last: String?
        var explicit = false
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// The screen now in view; nil = none. Any thread; never throws.
    public static func changed(_ name: String?) {
        state.withLock { $0.explicit = true }
        apply(name)
    }

    static func changedAutomatically(_ name: String) {
        if state.withLock({ $0.explicit }) { return }
        apply(name)
    }

    private static func apply(_ name: String?) {
        let differs = state.withLock { state -> Bool in
            let differs = state.last != name
            state.last = name
            return differs
        }
        Telemetry.setView(name)
        if differs, name != nil { Telemetry.event("view_changed") }
        #if canImport(UIKit)
        if differs {
            Task { @MainActor in ReplayCaptureCoordinator.scheduleCapture() }
        }
        #endif
    }

    static func reset() {
        state.withLock { $0 = State() }
    }
}

/// Turns a view controller's type name into a screen name, or nil when it is not a screen of the app
enum ViewNames {
    static let hostingPrefix = "UIHostingController<"

    static func name(forTypeName typeName: String) -> String? {
        var name = typeName
        if name.hasPrefix(hostingPrefix), name.hasSuffix(">") {
            // The root view's type names the screen when it is a plain type (ContentView); AnyView and wrappers do not
            name = String(name.dropFirst(hostingPrefix.count).dropLast())
            guard !["AnyView", "EmptyView"].contains(name) else { return nil }
        }
        guard !name.isEmpty, !name.hasPrefix("_"), name.unicodeScalars.allSatisfy(isIdentifierScalar) else { return nil }
        return name
    }

    private static func isIdentifierScalar(_ s: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s) || s == "_" || s == "."
    }
}
