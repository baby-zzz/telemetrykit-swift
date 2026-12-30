import Foundation
import Testing
@testable import TelemetryKitAutoInstrumentation

struct DeviceButtonsTests {
    @Test func aRunIsReportedAtItsStartAtATurnAndOncePerSecond() {
        var runs = ButtonRuns(pause: 0.4, flip: 0.25)
        #expect(runs.moved(by: 0, at: 0) == nil)
        #expect(runs.moved(by: .nan, at: 0) == nil)
        #expect(runs.moved(by: 1, at: 0) == .init(up: true, goesOn: false))
        #expect(runs.moved(by: 1, at: 0.1) == nil)
        #expect(runs.moved(by: -1, at: 0.2) == nil, "jitter")
        #expect(runs.moved(by: -1, at: 0.3) == .init(up: false, goesOn: false))
        #expect(runs.moved(by: -1, at: 0.6) == nil)
        #expect(runs.moved(by: -1, at: 0.95) == nil)
        #expect(runs.moved(by: -1, at: 1.3) == .init(up: false, goesOn: true))
        #expect(runs.moved(by: -1, at: 2) == .init(up: false, goesOn: false), "after a pause")
    }

    private let step = 0.0625

    @Test func oneVolumeStepIsAPressAndAHeldButtonGoesOn() {
        var volume = VolumeChanges(volume: 0.25, route: "speaker")
        #expect(volume.changed(to: 0.25 + step, route: "speaker", active: true, at: 10) == ["button": "volume_up", "action": "volume_changed"])
        #expect(volume.changed(to: 0.25, route: "speaker", active: true, at: 12) == ["button": "volume_down", "action": "volume_changed"])
        // Held: the first repeat after half a second, then every 0.1 s
        var held: [String] = []
        for (index, time) in ([20] + stride(from: 20.5, to: 21.4, by: 0.1)).enumerated() {
            if let event = volume.changed(to: 0.25 + step * Double(index + 1), route: "speaker", active: true, at: time) { held.append(event["action"] ?? "") }
        }
        #expect(held == ["volume_changed", "volume_changing"])
    }

    @Test func anotherRouteAJumpOrTheBackgroundIsNotAPress() {
        var volume = VolumeChanges(volume: 0.25, route: "speaker")
        #expect(volume.changed(to: 0.25 + step, route: "headphones", active: true, at: 1) == nil)
        #expect(volume.changed(to: 0.9, route: "headphones", active: true, at: 3) == nil)
        #expect(volume.changed(to: 0.9 - step, route: "headphones", active: false, at: 5) == nil)
        // and the next press counts from there
        #expect(volume.changed(to: 0.9, route: "headphones", active: true, at: 7)?["button"] == "volume_up")
    }
}

/// In the suite of the other tests that install the one global client: they run one after the other
extension LogicTests {
    @Test func turningTheCrownIsOneEvent() {
        TelemetryDeviceButtons.resetForTest()
        let telemetry = TestTelemetry()
        for index in 0..<6 { TelemetryDeviceButtons.crownTurned(by: 1, at: 100 + Double(index) * 0.02) }
        TelemetryDeviceButtons.crownTurned(by: -1, at: 103)
        #expect(telemetry.count("device_button") == 2)
        #expect(telemetry.count("\"crown\"") == 2)
        #expect(telemetry.count("\"up\"") == 1)
        #expect(telemetry.count("\"down\"") == 1)
    }
}
