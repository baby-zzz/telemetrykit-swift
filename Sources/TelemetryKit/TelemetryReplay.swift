import Foundation
import os

/// Facade for generic wireframe session replay, keyed by the active Faro `sessionId`.
public enum TelemetryReplay {
    private struct Installed: Sendable {
        var client: ReplayClient?
        var readyObserver: (@Sendable () -> Void)?
    }

    private static let current = OSAllocatedUnfairLock<Installed>(initialState: Installed())

    /// The configured replay client, or nil before `configure`.
    public static var client: ReplayClient? { current.withLock { $0.client } }

    /// Whether session replay is configured with a valid HTTP(S) ingest URL.
    public static var isAvailable: Bool {
        guard let url = client?.configuration.ingestURL, let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Whether the user has opted in to session replay.
    public static var isOptedIn: Bool { client?.isOptedIn ?? false }

    /// Configures process-wide session replay, sharing Faro's active `sessionId` and app metadata.
    public static func configure(_ configuration: ReplayConfiguration, defaults: UserDefaults = .standard,
                                 transport: any ReplayTransport = URLSessionReplayTransport()) {
        let replayClient = ReplayClient(
            configuration: configuration,
            transport: transport,
            defaults: defaults,
            sessionIDProvider: { Telemetry.currentSessionID },
            metadataProvider: { Telemetry.configuration.map(ReplayMetadata.init(configuration:)) },
            onSessionStarted: { sid in Telemetry.event("session_replay", ["replay_session_id": sid]) }
        )
        install(replayClient)
        replayClient.startSessionIfReady()
    }

    /// Replaces the replay client (tests; nil disables replay).
    public static func install(_ client: ReplayClient?) {
        let observer = current.withLock { installed -> (@Sendable () -> Void)? in
            installed.client = client
            return installed.readyObserver
        }
        client?.setReadyObserver(observer)
    }

    /// Enables or disables user opt-in; disabling immediately discards any unsent buffer.
    public static func setOptIn(_ enabled: Bool) {
        client?.setOptIn(enabled)
    }

    /// Pauses capture while `reason` holds (e.g. `"camera"`).
    public static func pause(_ reason: String) {
        client?.pause(reason)
    }

    /// Releases `reason`; resumes capture when no pause reasons remain.
    public static func resume(_ reason: String) {
        client?.resume(reason)
    }

    /// Flushes any buffered events and returns the active Faro `sessionId` if at least one chunk was uploaded.
    public static func activeSessionId() async -> String? {
        guard let client else { return nil }
        return await client.activeSessionId()
    }

    /// Discards upload credentials and unsent buffer when the user signs out.
    public static func onSignOut() {
        client?.onSignOut()
    }

    /// Records a captured wireframe snapshot when recording is active.
    public static func recordSnapshot(_ snapshot: WireframeSnapshot) {
        client?.recordSnapshot(snapshot)
    }

    /// Records a touch point against the latest captured wireframe snapshot.
    public static func recordTouch(x: Double, y: Double, timestampMs: Int64? = nil) {
        client?.recordTouch(x: x, y: y, timestampMs: timestampMs)
    }

    /// Flushes buffered replay events immediately.
    public static func flush() async {
        await client?.flush()
    }

    /// Registers a hook called when replay becomes ready to record (used by `TelemetryKitAutoInstrumentation`).
    public static func setReadyObserver(_ observer: (@Sendable () -> Void)?) {
        let activeClient = current.withLock { installed -> ReplayClient? in
            installed.readyObserver = observer
            return installed.client
        }
        activeClient?.setReadyObserver(observer)
    }

    static func applicationDidBecomeActive() {
        client?.startSessionIfReady()
    }

    static func applicationDidEnterBackground() async {
        await client?.flush()
    }
}
