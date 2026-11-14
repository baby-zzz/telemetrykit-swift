#if os(iOS) && canImport(MetricKit)
import Foundation
import MetricKit

/// MetricKit's crash/hang/CPU/disk diagnostics and exit counts, reduced to `ExitReport`s. Subscribes once; past payloads
/// (delivered at launch since iOS 15) go through the same de-duplication.
enum MetricKitBridge {
    nonisolated(unsafe) private static var subscriber: Subscriber?

    @MainActor
    static func install() {
        guard subscriber == nil else { return }
        let new = Subscriber(reporter: ExitReasonReporter())
        subscriber = new
        MXMetricManager.shared.add(new)
        new.didReceive(MXMetricManager.shared.pastDiagnosticPayloads)
        new.didReceive(MXMetricManager.shared.pastPayloads)
    }

    private final class Subscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
        let reporter: ExitReasonReporter

        init(reporter: ExitReasonReporter) {
            self.reporter = reporter
        }

        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            reporter.process(payloads.map { DiagnosticReport(payload: $0) })
        }

        func didReceive(_ payloads: [MXMetricPayload]) {
            reporter.process(payloads.map { MetricReport(payload: $0) })
        }
    }

    private struct DiagnosticReport: ExitReport {
        let rangeBegin: Date
        let rangeEnd: Date
        let diagnostics: [ExitDiagnostic]
        let exitCounts: [String: Double] = [:]

        init(payload: MXDiagnosticPayload) {
            rangeBegin = payload.timeStampBegin
            rangeEnd = payload.timeStampEnd
            var all: [ExitDiagnostic] = []
            for crash in payload.crashDiagnostics ?? [] {
                all.append(ExitDiagnostic(kind: .crash, exceptionType: crash.exceptionType?.intValue, signal: crash.signal?.intValue))
            }
            for _ in payload.hangDiagnostics ?? [] { all.append(ExitDiagnostic(kind: .hang, exceptionType: nil, signal: nil)) }
            for _ in payload.cpuExceptionDiagnostics ?? [] { all.append(ExitDiagnostic(kind: .cpuException, exceptionType: nil, signal: nil)) }
            for _ in payload.diskWriteExceptionDiagnostics ?? [] { all.append(ExitDiagnostic(kind: .diskWriteException, exceptionType: nil, signal: nil)) }
            diagnostics = all
        }
    }

    private struct MetricReport: ExitReport {
        let rangeBegin: Date
        let rangeEnd: Date
        let diagnostics: [ExitDiagnostic] = []
        let exitCounts: [String: Double]

        init(payload: MXMetricPayload) {
            rangeBegin = payload.timeStampBegin
            rangeEnd = payload.timeStampEnd
            var counts: [String: Double] = [:]
            if let exits = payload.applicationExitMetrics {
                let foreground = exits.foregroundExitData, background = exits.backgroundExitData
                counts["fg_normal"] = Double(foreground.cumulativeNormalAppExitCount)
                counts["fg_abnormal"] = Double(foreground.cumulativeAbnormalExitCount)
                counts["fg_memory_limit"] = Double(foreground.cumulativeMemoryResourceLimitExitCount)
                counts["fg_bad_access"] = Double(foreground.cumulativeBadAccessExitCount)
                counts["fg_illegal_instruction"] = Double(foreground.cumulativeIllegalInstructionExitCount)
                counts["fg_watchdog"] = Double(foreground.cumulativeAppWatchdogExitCount)
                counts["bg_normal"] = Double(background.cumulativeNormalAppExitCount)
                counts["bg_abnormal"] = Double(background.cumulativeAbnormalExitCount)
                counts["bg_memory_limit"] = Double(background.cumulativeMemoryResourceLimitExitCount)
                counts["bg_memory_pressure"] = Double(background.cumulativeMemoryPressureExitCount)
                counts["bg_bad_access"] = Double(background.cumulativeBadAccessExitCount)
                counts["bg_illegal_instruction"] = Double(background.cumulativeIllegalInstructionExitCount)
                counts["bg_cpu_limit"] = Double(background.cumulativeCPUResourceLimitExitCount)
                counts["bg_watchdog"] = Double(background.cumulativeAppWatchdogExitCount)
                counts["bg_locked_file"] = Double(background.cumulativeSuspendedWithLockedFileExitCount)
                counts["bg_task_timeout"] = Double(background.cumulativeBackgroundTaskAssertionTimeoutExitCount)
            }
            exitCounts = counts
        }
    }
}
#endif
