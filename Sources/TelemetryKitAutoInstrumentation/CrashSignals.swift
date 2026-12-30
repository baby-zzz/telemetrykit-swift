import Foundation
import TelemetryKit

/// The marker a fatal-signal handler leaves: one pre-built line `TKM1 <signal>\n`. Pure encode/decode, tested
/// everywhere; the handler itself only `write(2)`s a prebuilt copy.
enum CrashMarker {
    static let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE]

    static func record(for signal: Int32) -> [UInt8] {
        Array("TKM1 \(signal)\n".utf8)
    }

    /// The signal of the first valid line, or nil (empty, truncated or unknown content)
    static func decode(_ data: Data) -> Int32? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[0] == "TKM1", let number = Int32(parts[1]), signals.contains(number) { return number }
        }
        return nil
    }

    static func name(for signal: Int32) -> String {
        switch signal {
        case SIGABRT: "SIGABRT"
        case SIGSEGV: "SIGSEGV"
        case SIGBUS: "SIGBUS"
        case SIGILL: "SIGILL"
        case SIGTRAP: "SIGTRAP"
        case SIGFPE: "SIGFPE"
        default: "SIG\(signal)"
        }
    }

    private struct SignalError: CustomNSError, LocalizedError {
        static let errorDomain = "signal"
        let number: Int32
        var errorCode: Int { Int(number) }
        var errorDescription: String? { CrashMarker.name(for: number) }
    }

    /// The exception item for a marker: type = signal name, `where` = "uncaught", `fatal` = "true"
    static func exception(for signal: Int32, client: TelemetryClient, now: Date = Date()) -> FaroException {
        FaroException(type: name(for: signal), value: client.errorValue(SignalError(number: signal)), timestamp: FaroTimestamp.string(now),
                      context: ["where": "uncaught", "fatal": "true"])
    }
}

/// Fatal signals (how Swift runtime crashes arrive: SIGTRAP, SIGILL, SIGABRT...). `install` first turns the marker of the
/// previous run into one exception item, then chains `sigaction` handlers for SIGABRT/SIGSEGV/SIGBUS/SIGILL/SIGTRAP/SIGFPE.
/// The handler does only async-signal-safe work: `write(2)` of a pre-built record to a pre-opened file descriptor, then it
/// restores the previous disposition and re-raises, so Crashlytics or the system still see the crash. A recursion guard
/// stops a fault inside the handler, and a crash already recorded by the exception handler writes no marker.
enum CrashSignals {
    struct Entry {
        var signal: Int32
        var bytes: UnsafeMutablePointer<UInt8>
        var length: Int
    }

    nonisolated(unsafe) private static var entries: UnsafeMutablePointer<Entry>?
    nonisolated(unsafe) private static var previousActions: UnsafeMutablePointer<sigaction>?
    nonisolated(unsafe) private static var count = 0
    nonisolated(unsafe) private static var descriptor: Int32 = -1
    nonisolated(unsafe) private static var inHandler: Int32 = 0
    nonisolated(unsafe) private static var handled: Int32 = 0
    nonisolated(unsafe) private static var installed = false

    static var defaultMarkerURL: URL? {
        Telemetry.cachesFileURL("telemetrykit/crash-marker")
    }

    /// The exception handler recorded this crash itself: the signal that follows (its abort()) leaves no marker
    static func markHandled() {
        handled = 1
    }

    static func install(markerURL: URL?) {
        guard !installed else { return }
        installed = true
        if let markerURL {
            convertMarker(at: markerURL, client: Telemetry.client)
            try? FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            descriptor = open(markerURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        }
        guard descriptor >= 0 else { return }
        let table = UnsafeMutablePointer<Entry>.allocate(capacity: CrashMarker.signals.count)
        let previous = UnsafeMutablePointer<sigaction>.allocate(capacity: CrashMarker.signals.count)
        for (index, number) in CrashMarker.signals.enumerated() {
            let record = CrashMarker.record(for: number)
            let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: record.count)
            bytes.initialize(from: record, count: record.count)
            (table + index).initialize(to: Entry(signal: number, bytes: bytes, length: record.count))
            (previous + index).initialize(to: sigaction())
        }
        entries = table
        previousActions = previous
        count = CrashMarker.signals.count
        useAlternateStack()
        for index in 0..<count {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { signal in CrashSignals.handle(signal) }
            action.sa_flags = SA_ONSTACK
            sigemptyset(&action.sa_mask)
            sigaction(table[index].signal, &action, previous + index)
        }
    }

    /// Stack overflows crash on the stack that is gone: give the installing thread an alternate one when it has none
    private static func useAlternateStack() {
        #if !os(watchOS) // not available there: a stack overflow on a watch leaves no marker
        var current = stack_t()
        guard sigaltstack(nil, &current) == 0, current.ss_flags & SS_DISABLE != 0 else { return }
        let size = 64 * 1024
        var stack = stack_t(ss_sp: UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16), ss_size: size, ss_flags: 0)
        sigaltstack(&stack, nil)
        #endif
    }

    /// Async-signal-safe only: pointer reads, write(2), sigaction(2), raise(3). No allocation, no Swift containers, no locks.
    private static func handle(_ signal: Int32) {
        guard let entries, let previousActions else { return }
        var index = 0
        while index < count, entries[index].signal != signal { index += 1 }
        if inHandler == 0, index < count {
            inHandler = 1
            if handled == 0, descriptor >= 0 { _ = write(descriptor, entries[index].bytes, entries[index].length) }
            sigaction(signal, previousActions + index, nil)
        } else {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = SIG_DFL
            sigaction(signal, &action, nil)
        }
        raise(signal)
    }

    /// The previous run's marker becomes one exception item; the file is deleted. Without a client the marker is kept for a later launch.
    static func convertMarker(at url: URL, client: TelemetryClient?) {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        guard let client else { return }
        try? FileManager.default.removeItem(at: url)
        guard let signal = CrashMarker.decode(data) else { return }
        client.record(.exception(CrashMarker.exception(for: signal, client: client)))
    }
}
