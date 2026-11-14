import Foundation
import TelemetryKit

/// One diagnostic of a MetricKit diagnostic payload, reduced to what is sent: its kind and, for a crash, the Mach
/// exception type and the signal MetricKit reports. Never call stacks, never the diagnostic's JSON.
struct ExitDiagnostic: Equatable {
    enum Kind: String {
        case crash
        case hang
        case cpuException = "cpu_exception"
        case diskWriteException = "disk_write_exception"
    }

    var kind: Kind
    var exceptionType: Int?
    var signal: Int?
}

/// A MetricKit payload abstracted (tests use plain values; `MetricKitBridge` wraps the real ones)
protocol ExitReport {
    var rangeBegin: Date { get }
    var rangeEnd: Date { get }
    /// Diagnostic payloads only
    var diagnostics: [ExitDiagnostic] { get }
    /// Metric payloads only: cumulative exit counts by name (`fg_normal`, `bg_abnormal`...)
    var exitCounts: [String: Double] { get }
}

struct SimpleExitReport: ExitReport {
    var rangeBegin: Date
    var rangeEnd: Date
    var diagnostics: [ExitDiagnostic] = []
    var exitCounts: [String: Double] = [:]
}

/// What the reporter emits
enum ExitSignal: Equatable {
    case appExit([String: String])
    case counts([String: Double])
}

/// Turns reports into `app_exit` events and an `app_exit_counts` measurement, once per payload time range (MetricKit
/// redelivers past payloads at launch).
final class ExitReasonReporter: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let emit: @Sendable (ExitSignal) -> Void
    private let lock = NSLock()
    static let remembered = 32

    init(defaults: UserDefaults = .standard, key: String = "telemetrykit.exit-reports", emit: @escaping @Sendable (ExitSignal) -> Void = ExitReasonReporter.record) {
        self.defaults = defaults
        self.key = key
        self.emit = emit
    }

    static let record: @Sendable (ExitSignal) -> Void = { signal in
        switch signal {
        case .appExit(let attributes): Telemetry.event("app_exit", attributes)
        case .counts(let values): Telemetry.measurement("app_exit_counts", values)
        }
    }

    func process(_ reports: [any ExitReport]) {
        for report in reports { process(report) }
    }

    func process(_ report: any ExitReport) {
        let stamp = "\(Int(report.rangeBegin.timeIntervalSince1970))-\(Int(report.rangeEnd.timeIntervalSince1970))"
        let diagnosticsKey = "d:\(stamp)", countsKey = "m:\(stamp)"
        if !report.diagnostics.isEmpty, firstTime(diagnosticsKey) {
            for diagnostic in report.diagnostics { emit(.appExit(Self.attributes(diagnostic))) }
        }
        let counts = report.exitCounts.filter { $0.value > 0 }
        if !counts.isEmpty, firstTime(countsKey) { emit(.counts(counts)) }
    }

    private func firstTime(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var seen = defaults.stringArray(forKey: key) ?? []
        if seen.contains(id) { return false }
        seen.append(id)
        defaults.set(Array(seen.suffix(Self.remembered)), forKey: key)
        return true
    }

    static func attributes(_ diagnostic: ExitDiagnostic) -> [String: String] {
        var attributes = ["reason": diagnostic.kind.rawValue]
        if let type = diagnostic.exceptionType { attributes["exception_type"] = exceptionTypeName(type) }
        if let signal = diagnostic.signal { attributes["signal"] = CrashMarker.name(for: Int32(truncatingIfNeeded: signal)) }
        return attributes
    }

    /// Mach exception types (`EXC_*`)
    static func exceptionTypeName(_ type: Int) -> String {
        let names = [1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION", 5: "EXC_SOFTWARE", 6: "EXC_BREAKPOINT",
                     7: "EXC_SYSCALL", 8: "EXC_MACH_SYSCALL", 9: "EXC_RPC_ALERT", 10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD",
                     13: "EXC_CORPSE_NOTIFY"]
        return names[type] ?? "EXC_\(type)"
    }
}
