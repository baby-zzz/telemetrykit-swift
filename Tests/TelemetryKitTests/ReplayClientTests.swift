import Foundation
import Testing
@testable import TelemetryKit

@Suite(.serialized)
struct ReplayClientTests {
    // MARK: - Gates & Handshake

    @Test func optInDefaultsFalseAndRespectsAllGates() async throws {
        let transport = RecordingReplayTransport()
        let defaults = try #require(UserDefaults(suiteName: "tk-replay-\(UUID().uuidString)"))
        let token = ReplayBox<String?>("access-1")
        let session = ReplayBox<String?>("sess-00001")
        let started = ReplayBox<[String]>([])
        let client = Self.makeClient(
            transport: transport,
            defaults: defaults,
            accessToken: { token.value },
            sessionID: { session.value },
            onSessionStarted: { sid in started.withLock { $0.append(sid) } }
        )

        #expect(!client.isOptedIn)
        #expect(!client.canRecord)
        client.recordSnapshot(Self.snapshot())
        await client.flush()
        #expect(await transport.requests.isEmpty)

        // Opt-in enabled, but signed out (no bearer token): still does nothing
        token.value = nil
        client.setOptIn(true)
        #expect(client.isOptedIn)
        #expect(defaults.bool(forKey: "session_replay_opt_in"))
        #expect(!client.canRecord)
        client.recordSnapshot(Self.snapshot())
        await client.flush()
        #expect(await transport.requests.isEmpty)

        // Signed in, but no Faro session: still does nothing
        token.value = "access-1"
        session.value = nil
        #expect(!client.canRecord)
        client.recordSnapshot(Self.snapshot())
        await client.flush()
        #expect(await transport.requests.isEmpty)
        #expect(started.value.isEmpty)
    }

    @Test func samplingRefusalDeclinesSessionAndUploadsNothing() async throws {
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: ["record": false, "reason": "sampling"])
        let defaults = try #require(UserDefaults(suiteName: "tk-replay-\(UUID().uuidString)"))
        let started = ReplayBox<[String]>([])
        let client = Self.makeClient(
            transport: transport,
            defaults: defaults,
            onSessionStarted: { sid in started.withLock { $0.append(sid) } }
        )
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot())
        await client.flush()

        let requests = await transport.requests
        #expect(requests.count == 1)
        #expect(requests[0].url.path.hasSuffix("/session"))
        #expect(started.value.isEmpty)
        #expect(client.bufferedEventCount == 0)
        #expect(!client.canRecord)
        #expect(await client.activeSessionId() == nil)

        // Further snapshots in the same declined session are dropped without hitting the network
        client.recordSnapshot(Self.snapshot(width: 400))
        await client.flush()
        #expect(await transport.requests.count == 1)
    }

    @Test func uploadsGzippedChunksDeduplicatesSnapshotsAndReportsActiveSession() async throws {
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: [
            "record": true,
            "token": "upload-tok-1",
            "expiresAt": 2_000_000_000,
            "maxSessionBytes": 5_000_000,
            "maxChunkBytes": 256 * 1024,
            "bytesUsed": 0,
            "nextSeq": 0,
        ])
        await transport.enqueue(status: 204)
        await transport.enqueue(status: 204)

        let defaults = try #require(UserDefaults(suiteName: "tk-replay-\(UUID().uuidString)"))
        let started = ReplayBox<[String]>([])
        let client = Self.makeClient(
            transport: transport,
            defaults: defaults,
            onSessionStarted: { sid in started.withLock { $0.append(sid) } }
        )
        client.setOptIn(true)

        // Identical snapshot (ignoring timestamp & < 0.5 pt jitter) is deduplicated
        client.recordSnapshot(Self.snapshot(timestampMs: 1000, label: "Home"))
        client.recordSnapshot(Self.snapshot(timestampMs: 2000, xOffset: 0.1, label: "Home"))
        #expect(client.bufferedEventCount == 2) // 1 Meta + 1 FullSnapshot

        client.recordTouch(x: 50, y: 100, timestampMs: 2500)
        #expect(client.bufferedEventCount == 5) // +3 MouseInteraction (TouchStart, Click, TouchEnd)

        let activeID = await client.activeSessionId()
        #expect(activeID == "sess-00001")
        #expect(started.value == ["sess-00001"])

        let requests = await transport.requests
        #expect(requests.count == 2)

        // Check POST /session
        #expect(requests[0].url.path == "/replay/ingest/session")
        #expect(requests[0].headers["Authorization"] == "Bearer access-token-1")
        #expect(requests[0].headers["Content-Type"] == "application/json")
        let sessionBody = try #require(try JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        #expect(sessionBody["sessionId"] as? String == "sess-00001")
        #expect(sessionBody["app"] as? String == "test-app")
        #expect(sessionBody["version"] as? String == "1.0.0")
        #expect(sessionBody["platform"] as? String == "ios")
        #expect(sessionBody["environment"] as? String == "development")
        #expect(sessionBody["sdkName"] as? String == "telemetrykit-swift")
        #expect(sessionBody["sdkVersion"] as? String == TelemetryKitInfo.version)
        #expect(sessionBody["formFactor"] as? String == ReplayDevice.current?.formFactor.rawValue)
        #expect(sessionBody["screenShape"] as? String == ReplayDevice.current?.screenShape?.rawValue)

        // Check POST /chunk?seq=0
        #expect(requests[1].url.path == "/replay/ingest/chunk")
        #expect(requests[1].url.query == "seq=0")
        #expect(requests[1].headers["Authorization"] == "Replay upload-tok-1")
        #expect(requests[1].headers["Content-Type"] == "application/octet-stream")
        let inflated = try ReplayGzip.decompress(requests[1].body)
        let chunkJSON = try #require(String(data: inflated, encoding: .utf8))
        #expect(ReplayTripwire.isValidChunkJSON(chunkJSON))
        let events = try JSONDecoder().decode([RrwebEvent].self, from: inflated)
        #expect(events.map(\.type) == [4, 2, 3, 3, 3])

        // Viewport rotation emits fresh Meta + FullSnapshot and advances seq=1
        client.recordSnapshot(Self.snapshot(timestampMs: 3000, width: 844, height: 390, label: "Home"))
        await client.flush()
        let nextRequests = await transport.requests
        #expect(nextRequests.count == 3)
        #expect(nextRequests[2].url.query == "seq=1")
        let rotatedEvents = try JSONDecoder().decode([RrwebEvent].self, from: try ReplayGzip.decompress(nextRequests[2].body))
        #expect(rotatedEvents.map(\.type) == [4, 2])
    }

    // MARK: - Token refresh, 401 retry, 429 & caps

    @Test func chunk401TriggersReauthOnceAndRetriesSameSeq() async throws {
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-old", "expiresAt": 2_000_000_000])
        await transport.enqueue(status: 401)
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-fresh", "expiresAt": 2_000_001_000, "nextSeq": 0, "bytesUsed": 0])
        await transport.enqueue(status: 204)

        let defaults = try #require(UserDefaults(suiteName: "tk-replay-\(UUID().uuidString)"))
        let started = ReplayBox<[String]>([])
        let client = Self.makeClient(
            transport: transport,
            defaults: defaults,
            onSessionStarted: { sid in started.withLock { $0.append(sid) } }
        )
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot())

        let sid = await client.activeSessionId()
        #expect(sid == "sess-00001")
        #expect(started.value == ["sess-00001"]) // announced once even after token refresh

        let requests = await transport.requests
        #expect(requests.count == 4)
        #expect(requests[1].headers["Authorization"] == "Replay tok-old")
        #expect(requests[2].url.path.hasSuffix("/session"))
        #expect(requests[3].url.query == "seq=0")
        #expect(requests[3].headers["Authorization"] == "Replay tok-fresh")
    }

    @Test func nearExpiryTokenRefreshesBeforeUpload() async throws {
        let clock = ReplayBox(Date(timeIntervalSince1970: 1_000))
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-1", "expiresAt": 1_200])
        await transport.enqueue(status: 204)
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-2", "expiresAt": 5_000, "nextSeq": 1, "bytesUsed": 100])
        await transport.enqueue(status: 204)

        let defaults = try #require(UserDefaults(suiteName: "tk-replay-\(UUID().uuidString)"))
        let client = Self.makeClient(transport: transport, defaults: defaults, now: { clock.value })
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot(timestampMs: 1000))
        await client.flush()

        clock.value = Date(timeIntervalSince1970: 1_150) // within 60s of expiry
        client.recordSnapshot(Self.snapshot(timestampMs: 2000, width: 400))
        await client.flush()

        let requests = await transport.requests
        #expect(requests.count == 4)
        #expect(requests[2].url.path.hasSuffix("/session"))
        #expect(requests[3].headers["Authorization"] == "Replay tok-2")
    }

    @Test func stopsOn429OrSessionByteCap() async throws {
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: [
            "record": true,
            "token": "tok-1",
            "expiresAt": 2_000_000_000,
            "maxSessionBytes": 10_000,
            "maxChunkBytes": 10_000,
        ])
        await transport.enqueue(status: 429)

        let defaults = try #require(UserDefaults(suiteName: "tk-replay-\(UUID().uuidString)"))
        let client = Self.makeClient(transport: transport, defaults: defaults)
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot())
        await client.flush()

        #expect(!client.canRecord)
        #expect(await client.activeSessionId() == nil)
        client.recordSnapshot(Self.snapshot(width: 420))
        await client.flush()
        #expect(await transport.requests.count == 2)

        // Also test maxSessionBytes cap on client side before POST /chunk
        let cappedTransport = RecordingReplayTransport()
        await cappedTransport.enqueue(status: 200, json: [
            "record": true,
            "token": "tok-2",
            "expiresAt": 2_000_000_000,
            "maxSessionBytes": 10,
            "maxChunkBytes": 10_000,
        ])
        let cappedClient = Self.makeClient(transport: cappedTransport, defaults: defaults)
        cappedClient.setOptIn(true)
        cappedClient.recordSnapshot(Self.snapshot())
        await cappedClient.flush()
        #expect(await cappedTransport.requests.count == 1) // stopped before sending /chunk
        #expect(!cappedClient.canRecord)
    }

    @Test func sessionRotationFlushesPreviousSessionAndStartsNewOne() async throws {
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-s1", "expiresAt": 2_000_000_000])
        await transport.enqueue(status: 204)
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-s2", "expiresAt": 2_000_000_000])
        await transport.enqueue(status: 204)

        let defaults = try #require(UserDefaults(suiteName: "tk-replay-rot-\(UUID().uuidString)"))
        let session = ReplayBox<String?>("sess-00001")
        let started = ReplayBox<[String]>([])
        let client = Self.makeClient(
            transport: transport,
            defaults: defaults,
            sessionID: { session.value },
            onSessionStarted: { sid in started.withLock { $0.append(sid) } }
        )
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot(timestampMs: 1000))

        session.value = "sess-00002"
        client.recordSnapshot(Self.snapshot(timestampMs: 2000, label: "Save"))

        let active = await client.activeSessionId()
        #expect(active == "sess-00002")
        #expect(started.value == ["sess-00001", "sess-00002"])

        let requests = await transport.requests
        #expect(requests.count == 4)
        let body1 = try #require(try JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        let body2 = try #require(try JSONSerialization.jsonObject(with: requests[2].body) as? [String: Any])
        #expect(body1["sessionId"] as? String == "sess-00001")
        #expect(body2["sessionId"] as? String == "sess-00002")
        #expect(requests[1].url.query == "seq=0")
        #expect(requests[3].url.query == "seq=0")
    }

    @Test func double401AndBufferCapStopSession() async throws {
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-1", "expiresAt": 2_000_000_000])
        await transport.enqueue(status: 401)
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-2", "expiresAt": 2_000_000_000])
        await transport.enqueue(status: 401)

        let defaults = try #require(UserDefaults(suiteName: "tk-replay-401-\(UUID().uuidString)"))
        let client = Self.makeClient(transport: transport, defaults: defaults)
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot())
        await client.flush()
        #expect(!client.canRecord)
        #expect(await client.activeSessionId() == nil)
        #expect(await transport.requests.count == 4)

        // Tiny maxBufferBytes stops and discards buffered events without network requests
        let tinyTransport = RecordingReplayTransport()
        let tinyConfig = ReplayConfiguration(
            ingestURL: URL(string: "https://monitoring.test/replay/ingest")!,
            accessTokenProvider: { "access-token-1" },
            flushDelay: 3600,
            maxBufferBytes: 32
        )
        let tinyClient = ReplayClient(
            configuration: tinyConfig,
            transport: tinyTransport,
            defaults: defaults,
            sessionIDProvider: { "sess-tiny" },
            metadataProvider: { ReplayMetadata(app: "test-app", version: "1.0.0", platform: "ios", environment: "development") }
        )
        tinyClient.setOptIn(true)
        tinyClient.recordSnapshot(Self.snapshot())
        #expect(tinyClient.bufferedEventCount == 0)
        #expect(!tinyClient.canRecord)
    }

    // MARK: - Pause, resume, opt-out, sign-out, session rotation, facade

    @Test func pauseResumeOptOutAndSignOutLifecycle() async throws {
        let transport = RecordingReplayTransport()
        await transport.enqueue(status: 200, json: ["record": true, "token": "tok-1", "expiresAt": 2_000_000_000])
        await transport.enqueue(status: 204)

        let defaults = try #require(UserDefaults(suiteName: "tk-replay-\(UUID().uuidString)"))
        let token = ReplayBox<String?>("access-token-1")
        let client = Self.makeClient(transport: transport, defaults: defaults, accessToken: { token.value })
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot(timestampMs: 1000))
        #expect(client.bufferedEventCount == 2)

        // Multiple pause reasons: still paused until all are resumed
        client.pause("camera")
        client.pause("modal")
        #expect(client.isPaused && !client.canRecord)
        client.recordSnapshot(Self.snapshot(timestampMs: 1100, width: 400)) // ignored while paused
        client.resume("camera")
        #expect(client.isPaused)
        client.resume("modal")
        #expect(!client.isPaused && client.canRecord)
        await client.flush()
        #expect(await client.activeSessionId() == "sess-00001")

        // Turning opt-in off discards unsent buffer without uploading
        client.recordSnapshot(Self.snapshot(timestampMs: 1200, width: 410))
        #expect(client.bufferedEventCount == 2)
        client.setOptIn(false)
        #expect(client.bufferedEventCount == 0)
        #expect(await client.activeSessionId() == nil)
        await client.flush()
        let requestsAfterOptOut = await transport.requests
        #expect(requestsAfterOptOut.filter { $0.url.path.hasSuffix("/chunk") }.count == 1)

        // Re-enable opt-in, buffer event, then sign out: buffer is discarded immediately without uploading chunks
        client.setOptIn(true)
        client.recordSnapshot(Self.snapshot(timestampMs: 1300, width: 420))
        #expect(client.bufferedEventCount == 2)
        token.value = nil
        client.onSignOut()
        #expect(client.bufferedEventCount == 0)
        #expect(await client.activeSessionId() == nil)
        await client.flush()
        let finalRequests = await transport.requests
        #expect(finalRequests.filter { $0.url.path.hasSuffix("/chunk") }.count == 1)
    }

    @Test func facadeSharesFaroSessionAndRecordsSessionReplayEvent() async throws {
        let telemetryTransport = RecordingTelemetryTransport()
        let defaults = try #require(UserDefaults(suiteName: "tk-replay-facade-\(UUID().uuidString)"))
        var telemetryConfig = TelemetryTests.configuration()
        telemetryConfig.consentDefault = true
        telemetryConfig.sessionKey = "tk_replay_test_session"
        Telemetry.start(telemetryConfig, defaults: defaults, transport: telemetryTransport)
        Telemetry.setRemoteEnabled(true)
        defer {
            TelemetryReplay.install(nil)
            Telemetry.install(nil)
        }

        let replayTransport = RecordingReplayTransport()
        await replayTransport.enqueue(status: 200, json: ["record": true, "token": "tok-facade", "expiresAt": 2_000_000_000])
        await replayTransport.enqueue(status: 204)

        let replayConfig = ReplayConfiguration(
            ingestURL: URL(string: "https://monitoring.test/replay/ingest")!,
            accessTokenProvider: { "bearer-jwt" },
            safeLabels: ["Monitor"],
            flushDelay: 3600
        )
        TelemetryReplay.configure(replayConfig, defaults: defaults, transport: replayTransport)
        #expect(TelemetryReplay.isAvailable)
        #expect(!TelemetryReplay.isOptedIn)

        Telemetry.applicationDidBecomeActive()
        let faroSID = try #require(Telemetry.currentSessionID)

        TelemetryReplay.setOptIn(true)
        TelemetryReplay.recordSnapshot(Self.snapshot(label: "Monitor"))
        let activeSID = await TelemetryReplay.activeSessionId()
        #expect(activeSID == faroSID)

        _ = await Telemetry.client?.flush()
        let faroPayloads = try await telemetryTransport.payloads()
        let replayEvents = faroPayloads.flatMap { $0.events ?? [] }.filter { $0.name == "session_replay" }
        #expect(replayEvents.count == 1)
        #expect(replayEvents.first?.attributes?["replay_session_id"] == faroSID)
    }

    // MARK: - Helpers

    private static func makeClient(
        transport: RecordingReplayTransport,
        defaults: UserDefaults,
        accessToken: @escaping @Sendable () -> String? = { "access-token-1" },
        sessionID: @escaping @Sendable () -> String? = { "sess-00001" },
        onSessionStarted: @escaping @Sendable (String) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = Date.init
    ) -> ReplayClient {
        let config = ReplayConfiguration(
            ingestURL: URL(string: "https://monitoring.test/replay/ingest")!,
            accessTokenProvider: accessToken,
            safeLabels: ["Home", "Save"],
            flushDelay: 3600
        )
        return ReplayClient(
            configuration: config,
            transport: transport,
            defaults: defaults,
            sessionIDProvider: sessionID,
            metadataProvider: { ReplayMetadata(app: "test-app", version: "1.0.0", platform: "ios", environment: "development") },
            onSessionStarted: onSessionStarted,
            now: now
        )
    }

    private static func snapshot(timestampMs: Int64 = 1000, width: Int = 390, height: Int = 844,
                                 xOffset: Double = 0, label: String = "Home") -> WireframeSnapshot {
        WireframeSnapshot(
            timestampMs: timestampMs,
            viewportWidth: width,
            viewportHeight: height,
            screenName: "home",
            roots: [
                WireframeNode(
                    id: 1,
                    role: .button,
                    rect: WireframeRect(left: 20 + xOffset, top: 80, width: 120, height: 44),
                    zIndex: 1,
                    identifier: "action-btn",
                    label: label
                )
            ]
        )
    }
}

actor RecordingReplayTransport: ReplayTransport {
    struct CapturedRequest: Sendable {
        var url: URL
        var headers: [String: String]
        var body: Data
    }

    private(set) var requests: [CapturedRequest] = []
    private var queued: [ReplayHTTPResponse] = []

    func enqueue(status: Int, json: [String: Any]? = nil) {
        let data = json.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        queued.append(ReplayHTTPResponse(status: status, body: data))
    }

    func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> ReplayHTTPResponse {
        requests.append(CapturedRequest(url: url, headers: headers, body: body))
        if queued.isEmpty { return ReplayHTTPResponse(status: 204) }
        return queued.removeFirst()
    }
}

final class ReplayBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}
