import Foundation
import os
import TelemetryKit

/// Uncaught Objective-C/Foundation exceptions. `install` chains `NSSetUncaughtExceptionHandler`: the crash is recorded
/// through the core (type = the exception's name, value = the core's error value with the reason, scrubbed; no stack
/// frames; context `where` = "uncaught", `thread` = "main" or "background", `fatal` = "true"), the queue is written to the
/// core's pending file synchronously (no network on the crashing thread; it is sent on the next launch) and then the
/// previous handler runs, always.
enum UncaughtExceptions {
    private struct ExceptionError: CustomNSError, LocalizedError {
        static let errorDomain = "NSException"
        let reason: String
        var errorCode: Int { 0 }
        var errorDescription: String? { reason }
    }

    private static let handling = OSAllocatedUnfairLock(initialState: false)
    nonisolated(unsafe) private static var previous: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) private static var installedHandler = false

    static func install() {
        guard !installedHandler else { return }
        installedHandler = true
        previous = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            UncaughtExceptions.run(exception, record: UncaughtExceptions.record, previous: UncaughtExceptions.previous)
        }
    }

    /// Records, then calls `previous`, even when recording fails. A second exception while handling skips recording.
    static func run(_ exception: NSException, record: (NSException) throws -> Void, previous: (@convention(c) (NSException) -> Void)?) {
        let reentered = handling.withLock { busy -> Bool in
            if busy { return true }
            busy = true
            return false
        }
        defer { if !reentered { handling.withLock { $0 = false } } }
        if !reentered {
            do { try record(exception) } catch {}
            CrashSignals.markHandled()
        }
        previous?(exception)
    }

    static func record(_ exception: NSException) throws {
        guard let client = Telemetry.client else { return }
        let reason = exception.reason ?? ""
        client.record(.exception(FaroException(type: exception.name.rawValue, value: client.errorValue(ExceptionError(reason: reason)),
                                               timestamp: FaroTimestamp.string(Date()),
                                               context: ["where": "uncaught", "thread": Thread.isMainThread ? "main" : "background", "fatal": "true"])))
        client.persist()
    }
}
