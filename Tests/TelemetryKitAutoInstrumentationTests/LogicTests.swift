import Foundation
import Testing
@testable import TelemetryKit
@testable import TelemetryKitAutoInstrumentation

@Suite(.serialized)
struct LogicTests {
    // MARK: - Tap ids

    @Test func automaticIdPolicy() {
        let ids = TapIds.automatic
        #expect(ids.resolve("sign-in-button") == "sign-in-button")
        #expect(ids.resolve("tab.monitor:1") == "tab.monitor:1")
        #expect(ids.resolve(nil) == "")
        #expect(ids.resolve("") == "")
        #expect(ids.resolve("member-jane@example.com") == "[masked]")
        #expect(ids.resolve("camera-123456") == "[masked]")
        #expect(ids.resolve("camera-123") == "camera-123")
        #expect(ids.resolve("1st-button") == "[masked]")
        #expect(ids.resolve("has space") == "[masked]")
        #expect(ids.resolve(String(repeating: "a", count: 65)) == "[masked]")
        #expect(ids.resolve(String(repeating: "a", count: 64)) == String(repeating: "a", count: 64))
    }

    @Test func automaticIdPolicyMasksGeneratedSegments() {
        let ids = TapIds.automatic
        #expect(ids.resolve("alert-camera-14362eaf-1b2c-4d3e-8f9a-0123456789ab") == "[masked]")
        #expect(ids.resolve("alert-camera-ab12cd34-ef56") == "[masked]")
        #expect(ids.resolve("cam-deadbeef") == "cam-deadbeef")
        #expect(ids.resolve("ipv4-field") == "ipv4-field")
    }

    @Test func allowListIdPolicy() {
        let ids = TapIds.allowList(literals: ["sign-in-button"], templates: ["monitor-tile-*", "add-*-camera"])
        #expect(ids.resolve("sign-in-button") == "sign-in-button")
        #expect(ids.resolve("monitor-tile-Nursery") == "monitor-tile-*")
        #expect(ids.resolve("monitor-tile-") == "monitor-tile-*")
        #expect(ids.resolve("add-ip-camera") == "add-*-camera")
        #expect(ids.resolve("other") == "[masked]")
        #expect(ids.resolve(nil) == "")
        #expect(TapIds.glob("a*b*c", matches: "aXbYc"))
        #expect(!TapIds.glob("a*b", matches: "aXbY"))
    }

    // MARK: - Tap recognition

    @Test func recognisesShortStationaryTapsOnly() {
        var recognizer = TapRecognizer()
        #expect(recognizer.handle(id: 1, phase: .began, x: 10, y: 10, time: 0) == nil)
        #expect(recognizer.handle(id: 1, phase: .ended, x: 12, y: 11, time: 0.1) == TapRecognizer.Tap(x: 12, y: 11))
        // too long
        _ = recognizer.handle(id: 2, phase: .began, x: 0, y: 0, time: 1)
        #expect(recognizer.handle(id: 2, phase: .ended, x: 0, y: 0, time: 1.6) == nil)
        // moved (a scroll or swipe)
        _ = recognizer.handle(id: 3, phase: .began, x: 0, y: 0, time: 2)
        _ = recognizer.handle(id: 3, phase: .moved, x: 40, y: 0, time: 2.05)
        #expect(recognizer.handle(id: 3, phase: .ended, x: 0, y: 0, time: 2.1) == nil)
        // cancelled
        _ = recognizer.handle(id: 4, phase: .began, x: 0, y: 0, time: 3)
        _ = recognizer.handle(id: 4, phase: .cancelled, x: 0, y: 0, time: 3.1)
        #expect(recognizer.handle(id: 4, phase: .ended, x: 0, y: 0, time: 3.1) == nil)
        // two fingers are no tap, and the next single tap works again
        _ = recognizer.handle(id: 5, phase: .began, x: 0, y: 0, time: 4)
        _ = recognizer.handle(id: 6, phase: .began, x: 5, y: 5, time: 4.01)
        #expect(recognizer.handle(id: 5, phase: .ended, x: 0, y: 0, time: 4.1) == nil)
        #expect(recognizer.handle(id: 6, phase: .ended, x: 5, y: 5, time: 4.1) == nil)
        _ = recognizer.handle(id: 7, phase: .began, x: 1, y: 1, time: 5)
        #expect(recognizer.handle(id: 7, phase: .ended, x: 1, y: 1, time: 5.1) != nil)
    }

    // MARK: - Views

    @Test func hostingControllersAreNamedByTheirPlainRootType() {
        #expect(ViewNames.name(forTypeName: "SettingsViewController") == "SettingsViewController")
        #expect(ViewNames.name(forTypeName: "UIHostingController<ContentView>") == "ContentView")
        #expect(ViewNames.name(forTypeName: "UIHostingController<AnyView>") == nil)
        #expect(ViewNames.name(forTypeName: "UIHostingController<ModifiedContent<A, B>>") == nil)
        #expect(ViewNames.name(forTypeName: "NavigationStackHostingController<AnyView>") == nil)
        #expect(ViewNames.name(forTypeName: "_UIRemoteViewController") == nil)
        #expect(ViewNames.name(forTypeName: "") == nil)
    }

    @Test func viewChangesAreDeduplicatedAndManualNamesWin() {
        TelemetryViews.reset()
        let telemetry = TestTelemetry()
        TelemetryViews.changedAutomatically("Home")
        TelemetryViews.changedAutomatically("Home")
        TelemetryViews.changedAutomatically("Settings")
        #expect(telemetry.count("view_changed") == 2)
        TelemetryViews.changed("monitor")
        TelemetryViews.changed("monitor")
        #expect(telemetry.count("view_changed") == 3)
        TelemetryViews.changedAutomatically("Other")   // automatic names stop once the app names a screen
        #expect(telemetry.count("view_changed") == 3)
        #expect(telemetry.queued.contains("\"monitor\""))
        TelemetryViews.changed(nil)
        #expect(telemetry.count("view_changed") == 3)
        TelemetryViews.reset()
    }

    // MARK: - Exit reasons

    private func diagnosticReport(_ begin: TimeInterval, _ end: TimeInterval) -> SimpleExitReport {
        SimpleExitReport(rangeBegin: Date(timeIntervalSince1970: begin), rangeEnd: Date(timeIntervalSince1970: end), diagnostics: [
            ExitDiagnostic(kind: .crash, exceptionType: 1, signal: 11),
            ExitDiagnostic(kind: .hang, exceptionType: nil, signal: nil),
        ])
    }

    @Test func exitDiagnosticsMapToAppExitAndAreDeduplicatedPerRange() throws {
        let defaults = try #require(UserDefaults(suiteName: "tk-exit-\(UUID().uuidString)"))
        let emitted = Box<[ExitSignal]>([])
        let reporter = ExitReasonReporter(defaults: defaults) { emitted.value.append($0) }
        reporter.process(diagnosticReport(100, 200))
        reporter.process([diagnosticReport(100, 200), diagnosticReport(300, 400)])
        #expect(emitted.value == [
            .appExit(["reason": "crash", "exception_type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"]),
            .appExit(["reason": "hang"]),
            .appExit(["reason": "crash", "exception_type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"]),
            .appExit(["reason": "hang"]),
        ])
        // a new reporter on the same defaults (the next launch) still knows
        let again = Box<[ExitSignal]>([])
        ExitReasonReporter(defaults: defaults) { again.value.append($0) }.process(diagnosticReport(100, 200))
        #expect(again.value.isEmpty)
    }

    @Test func exitCountsBecomeOneMeasurementWithoutZeros() throws {
        let defaults = try #require(UserDefaults(suiteName: "tk-exit-\(UUID().uuidString)"))
        let emitted = Box<[ExitSignal]>([])
        let reporter = ExitReasonReporter(defaults: defaults) { emitted.value.append($0) }
        let report = SimpleExitReport(rangeBegin: Date(timeIntervalSince1970: 1), rangeEnd: Date(timeIntervalSince1970: 2),
                                      exitCounts: ["fg_normal": 4, "bg_abnormal": 0, "bg_memory_pressure": 2])
        reporter.process(report)
        reporter.process(report)
        reporter.process(SimpleExitReport(rangeBegin: Date(timeIntervalSince1970: 5), rangeEnd: Date(timeIntervalSince1970: 6), exitCounts: ["fg_normal": 0]))
        #expect(emitted.value == [.counts(["fg_normal": 4, "bg_memory_pressure": 2])])
        #expect(ExitReasonReporter.exceptionTypeName(99) == "EXC_99")
    }

    @Test func exitSignalsRespectTheCoreGates() {
        // .unknown records like .enabled but sends nothing: .enabled starts a flush at once, which can send and drop
        // what this test reads back from the queue
        let on = TestTelemetry(consent: true, remote: .unknown)
        ExitReasonReporter.record(.appExit(["reason": "hang"]))
        ExitReasonReporter.record(.counts(["fg_normal": 1]))
        #expect(on.count("app_exit\"") >= 1)
        #expect(on.count("app_exit_counts") == 1)
        let off = TestTelemetry(consent: false, remote: .enabled)
        ExitReasonReporter.record(.appExit(["reason": "hang"]))
        #expect(off.client.pendingCount == 0)
        let killed = TestTelemetry(consent: true, remote: .disabled)
        ExitReasonReporter.record(.appExit(["reason": "hang"]))
        #expect(killed.client.pendingCount == 0)
    }

    // MARK: - Uncaught exceptions

    @Test func exceptionHandlerAlwaysCallsThePreviousHandler() {
        let calls = Box(0)
        UncaughtExceptions.run(NSException(name: .genericException, reason: "x", userInfo: nil), record: { _ in calls.value += 1 }, previous: { _ in
            ExceptionChain.previousCalls.value += 1
        })
        #expect(calls.value == 1)
        #expect(ExceptionChain.previousCalls.value == 1)
        struct Boom: Error {}
        UncaughtExceptions.run(NSException(name: .genericException, reason: "y", userInfo: nil), record: { _ in throw Boom() }, previous: { _ in
            ExceptionChain.previousCalls.value += 1
        })
        #expect(ExceptionChain.previousCalls.value == 2)
        UncaughtExceptions.run(NSException(name: .genericException, reason: "z", userInfo: nil), record: { _ in }, previous: nil)
    }

    @Test func uncaughtExceptionIsRecordedWithoutStackAndPersisted() throws {
        let telemetry = TestTelemetry(consent: true, remote: .unknown)
        let exception = NSException(name: NSExceptionName("NSInvalidArgumentException"), reason: "bad url?token=abc and a@b.com", userInfo: nil)
        try UncaughtExceptions.record(exception)
        let json = (try? String(contentsOf: telemetry.store, encoding: .utf8)) ?? ""   // written by the handler itself, no explicit persist here
        #expect(json.contains("NSInvalidArgumentException"))
        #expect(json.contains("uncaught"))
        #expect(json.contains("fatal"))
        #expect(json.contains("?token=[REDACTED]"))
        #expect(json.contains("[email]"))
        #expect(!json.contains("abc"))
        #expect(!json.contains("stacktrace"))
    }

    @Test func uncaughtExceptionHonoursConsent() throws {
        let telemetry = TestTelemetry(consent: false, remote: .enabled)
        try UncaughtExceptions.record(NSException(name: .genericException, reason: "r", userInfo: nil))
        #expect(telemetry.client.pendingCount == 0)
        #expect(!FileManager.default.fileExists(atPath: telemetry.store.path))
    }

    // MARK: - Fatal signal marker

    @Test func markerRoundTrip() {
        for signal in CrashMarker.signals {
            #expect(CrashMarker.decode(Data(CrashMarker.record(for: signal))) == signal)
        }
        #expect(CrashMarker.decode(Data()) == nil)
        #expect(CrashMarker.decode(Data("TKM1 ".utf8)) == nil)
        #expect(CrashMarker.decode(Data("TKM1 999\n".utf8)) == nil)
        #expect(CrashMarker.decode(Data("garbage\nTKM1 6\nTKM1 11\n".utf8)) == SIGABRT)
        #expect(CrashMarker.name(for: SIGTRAP) == "SIGTRAP")
        #expect(CrashMarker.name(for: 99) == "SIG99")
    }

    @Test func markerBecomesOneExceptionAtNextLaunchAndIsDeleted() throws {
        let telemetry = TestTelemetry(consent: true, remote: .unknown)
        let url = FileManager.default.temporaryDirectory.appending(path: "tk-marker-\(UUID().uuidString)")
        try Data(CrashMarker.record(for: SIGTRAP) + CrashMarker.record(for: SIGSEGV)).write(to: url)
        CrashSignals.convertMarker(at: url, client: telemetry.client)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(telemetry.count("\"type\":\"SIGTRAP\"") == 1)
        #expect(telemetry.count("\"type\":\"SIGSEGV\"") == 0)
        #expect(telemetry.queued.contains("fatal"))
        #expect(telemetry.queued.contains("uncaught"))
    }

    @Test func markerWaitsForAClientAndEmptyMarkersAreIgnored() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "tk-marker-\(UUID().uuidString)")
        try Data(CrashMarker.record(for: SIGABRT)).write(to: url)
        CrashSignals.convertMarker(at: url, client: nil)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let telemetry = TestTelemetry(consent: false, remote: .enabled)
        CrashSignals.convertMarker(at: url, client: telemetry.client)   // consent off: dropped by the core, marker still consumed
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(telemetry.client.pendingCount == 0)
        try Data().write(to: url)
        CrashSignals.convertMarker(at: url, client: telemetry.client)
        #expect(telemetry.client.pendingCount == 0)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Core stays free of the companion's frameworks

    @Test func coreImportsNoCompanionFrameworksAndUIKitOnlyBehindCanImport() throws {
        let core = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/TelemetryKit")
        let files = try FileManager.default.contentsOfDirectory(at: core, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            var guarded = 0
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#if canImport(UIKit)") { guarded += 1 }
                if trimmed.hasPrefix("#endif"), guarded > 0 { guarded -= 1 }
                for banned in ["import SwiftUI", "import MetricKit", "import TelemetryKitAutoInstrumentation"] {
                    #expect(!trimmed.hasPrefix(banned), "\(file.lastPathComponent) imports \(banned)")
                }
                if trimmed == "import UIKit" { #expect(guarded > 0, "\(file.lastPathComponent) imports UIKit outside #if canImport(UIKit)") }
            }
        }
    }
}

enum ExceptionChain {
    static let previousCalls = Box(0)
}
