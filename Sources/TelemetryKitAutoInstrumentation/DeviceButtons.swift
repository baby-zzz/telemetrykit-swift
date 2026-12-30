import Foundation
import TelemetryKit

/// The device's own buttons, as `device_button` events (`button`, `action`), so a replay can show them on the drawn device.
///
/// Apple's systems keep nearly all button presses to themselves: an app is never told about the side button, the Action
/// button or a press of the Digital Crown, and nothing is guessed for them. What is left:
/// - **iPhone volume** (automatic with `Options.buttons`): the output volume changed by one step while the app was active.
///   Control Center's slider can do that too, so the event says `volume_changed`, and `volume_changing` while it goes on (a
///   button held down). A press at full or zero volume changes nothing, and the system reports the volume only while an
///   audio session is active. The app's audio session is only read, never set up or activated.
/// - **Turns of the crown** a watch view handles itself with `digitalCrownRotation`: call `crownTurned(by:)`.
public enum TelemetryDeviceButtons {
    static let event: StaticString = "device_button"
    private static let turns = NSLockedBox(ButtonRuns(pause: 0.4, flip: 0.25))

    /// Call it with every change of the value bound to `digitalCrownRotation`; one turn becomes one event (`turn`, with
    /// `direction` `up`/`down`), and one more per second while it goes on.
    public static func crownTurned(by amount: Double) {
        crownTurned(by: amount, at: ProcessInfo.processInfo.systemUptime)
    }

    static func crownTurned(by amount: Double, at time: TimeInterval) {
        guard let run = turns.withLock({ $0.moved(by: amount, at: time) }) else { return }
        Telemetry.event(event, ["button": "crown", "action": "turn", "direction": run.up ? "up" : "down"])
    }

    static func resetForTest() { turns.withLock { $0 = ButtonRuns(pause: 0.4, flip: 0.25) } }
}

/// Many small changes in one direction are one run: reports its start, a change of direction, and once per second while it
/// goes on. Pure, so it is tested everywhere.
struct ButtonRuns {
    struct Report: Equatable {
        var up: Bool
        /// The run was reported before and still goes on
        var goesOn: Bool
    }

    static let repeatInterval: TimeInterval = 1
    /// Longer than this without a change ends a run
    let pause: TimeInterval
    /// A change of direction sooner than this after the last report is jitter
    let flip: TimeInterval
    private var lastChange: TimeInterval?
    private var lastReport: (up: Bool, time: TimeInterval)?

    init(pause: TimeInterval, flip: TimeInterval) {
        self.pause = pause
        self.flip = flip
    }

    mutating func moved(by amount: Double, at time: TimeInterval) -> Report? {
        guard amount != 0, amount.isFinite else { return nil }
        let up = amount > 0
        let started = lastChange.map { time - $0 > pause } ?? true
        lastChange = time
        let since = lastReport.map { time - $0.time } ?? .infinity
        let turned = lastReport.map { $0.up != up } ?? false
        guard started || turned && since >= flip || since >= Self.repeatInterval else { return nil }
        lastReport = (up, time)
        return Report(up: up, goesOn: !started && !turned)
    }
}

/// Which changes of the output volume look like the volume buttons. Pure, so it is tested everywhere.
struct VolumeChanges {
    /// One press moves the volume by 1/16; a bigger jump is another route, another volume kind or a dragged slider
    static let largestStep = 0.07

    private var last: (volume: Double, route: String)
    // A held button repeats about every 0.1 s after the first half second
    private var runs = ButtonRuns(pause: 0.55, flip: 0)

    init(volume: Double, route: String) { last = (volume, route) }

    /// `route`: where the sound goes and in which mode; each has a volume of its own, so a change of it is not a press.
    /// `active`: whether the app is in front.
    mutating func changed(to volume: Double, route: String, active: Bool, at time: TimeInterval) -> [String: String]? {
        let before = last
        last = (volume, route)
        let step = volume - before.volume
        guard active, route == before.route, abs(step) <= Self.largestStep, let run = runs.moved(by: step, at: time) else { return nil }
        return ["button": run.up ? "volume_up" : "volume_down", "action": run.goesOn ? "volume_changing" : "volume_changed"]
    }
}

/// `OSAllocatedUnfairLock` for state that is not Sendable by itself
final class NSLockedBox<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(_ state: State) { self.state = state }

    func withLock<Result>(_ body: (inout State) -> Result) -> Result { lock.withLock { body(&state) } }
}

#if os(iOS)
import AVFAudio
import UIKit

/// Watches `AVAudioSession.outputVolume` (read only) and the app leaving the screen. Installs once.
@MainActor
enum DeviceButtonObserver {
    private static var volume: NSKeyValueObservation?
    private static var left: (any NSObjectProtocol)?

    static func install() {
        guard volume == nil else { return }
        left = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Telemetry.event("app_left")
        }
        let session = AVAudioSession.sharedInstance()
        let changes = NSLockedBox(VolumeChanges(volume: Double(session.outputVolume), route: route(of: session)))
        // Asking the audio session can take a moment, so never on the main thread
        let queue = DispatchQueue(label: "telemetrykit.volume", qos: .utility)
        volume = session.observe(\.outputVolume, options: [.new]) { session, change in
            guard let new = change.newValue else { return }
            let time = ProcessInfo.processInfo.systemUptime
            queue.async {
                let route = route(of: session)
                DispatchQueue.main.async {
                    let active = UIApplication.shared.applicationState == .active
                    guard let attributes = changes.withLock({ $0.changed(to: Double(new), route: route, active: active, at: time) }) else { return }
                    Telemetry.event(TelemetryDeviceButtons.event, attributes)
                }
            }
        }
    }

    private nonisolated static func route(of session: AVAudioSession) -> String {
        ([session.category.rawValue, session.mode.rawValue] + session.currentRoute.outputs.map(\.uid)).joined(separator: "|")
    }
}
#endif

#if os(watchOS)
import WatchKit

/// The app leaving the watch's screen (the crown pressed, the wrist lowered). Installs once.
@MainActor
enum DeviceButtonObserver {
    private static var left: (any NSObjectProtocol)?

    static func install() {
        guard left == nil else { return }
        left = NotificationCenter.default.addObserver(forName: WKApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Telemetry.event("app_left")
        }
    }
}
#endif
