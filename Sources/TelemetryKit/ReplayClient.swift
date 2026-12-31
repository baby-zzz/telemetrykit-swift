import Foundation
import os

/// Session replay state machine: manages opt-in, pauses, session handshake (`POST /session`), snapshot deduplication,
/// batching, client-side tripwire checks, gzip compression, and chunk upload (`POST /chunk?seq=N`).
public final class ReplayClient: @unchecked Sendable {
    private struct Viewport: Equatable, Sendable {
        var width: Int
        var height: Int
    }

    private struct SessionGrant: Sendable {
        var token: String
        var expiresAt: Date
        var maxSessionBytes: Int
        var maxChunkBytes: Int
        var bytesSent: Int
        var seq: Int
    }

    private struct SealedBatch: Sendable {
        var sessionID: String
        var events: [Data]
    }

    private enum FlushWork: Sendable {
        case sealed(SealedBatch)
        case current(sessionID: String, events: [Data])
    }

    private struct SessionRequest: Encodable {
        var sessionId: String
        var app: String
        var version: String
        var platform: String
        var environment: String
        var formFactor: String?
        var screenShape: String?
        /// This library, also when the app set its own `Configuration.sdk`
        var sdkName = TelemetryKitInfo.name
        var sdkVersion = TelemetryKitInfo.version
    }

    private struct SessionResponse: Decodable {
        var record: Bool
        var token: String?
        var expiresAt: TimeInterval?
        var maxSessionBytes: Int?
        var maxChunkBytes: Int?
        var bytesUsed: Int?
        var nextSeq: Int?
    }

    private struct HandshakeEntry: Sendable {
        var id: UUID
        var task: Task<SessionGrant?, Never>
    }

    private struct State: Sendable {
        var optedIn: Bool
        var pauses: Set<String> = []
        var declined: Set<String> = []
        var announcedSessions: Set<String> = []

        var sessionID: String?
        var grants: [String: SessionGrant] = [:]
        var handshakeTasks: [String: HandshakeEntry] = [:]

        var lastSnapshot: WireframeSnapshot?
        var lastFingerprint: WireframeFingerprint?
        var lastViewport: Viewport?
        var lastNodeIDMap: [Int: Int] = [:]
        var lastBodyNodeID = -1
        var hasMetaInSession = false

        var buffer: [Data] = []
        var bufferBytes = 0
        var sealedBatches: [SealedBatch] = []

        var flushTimer: Task<Void, Never>?
        var activeDrain: Task<Void, Never>?
        var readyObserver: (@Sendable () -> Void)?
    }

    public let configuration: ReplayConfiguration
    private let transport: any ReplayTransport
    private let defaults: UserDefaults
    private let encoder: RrwebEncoder
    private let sessionIDProvider: @Sendable () -> String?
    private let metadataProvider: @Sendable () -> ReplayMetadata?
    private let onSessionStarted: @Sendable (String) -> Void
    private let now: @Sendable () -> Date
    private let state: OSAllocatedUnfairLock<State>

    public init(configuration: ReplayConfiguration, transport: any ReplayTransport = URLSessionReplayTransport(),
                defaults: UserDefaults = .standard, scrub: TelemetryScrub = .default,
                sessionIDProvider: @escaping @Sendable () -> String?,
                metadataProvider: @escaping @Sendable () -> ReplayMetadata?,
                onSessionStarted: @escaping @Sendable (String) -> Void = { _ in },
                now: @escaping @Sendable () -> Date = Date.init) {
        self.configuration = configuration
        self.transport = transport
        self.defaults = defaults
        encoder = RrwebEncoder(safeLabels: configuration.safeLabels, blockedIdentifiers: configuration.blockedIdentifiers, scrub: scrub,
                               ids: configuration.replayIds, unmaskedIdentifiers: configuration.unmaskedIdentifiers)
        self.sessionIDProvider = sessionIDProvider
        self.metadataProvider = metadataProvider
        self.onSessionStarted = onSessionStarted
        self.now = now
        let initialOptIn = defaults.object(forKey: configuration.optInKey) as? Bool ?? configuration.optInDefault
        state = OSAllocatedUnfairLock(initialState: State(optedIn: initialOptIn))
    }

    // MARK: - Gates and status

    public var isOptedIn: Bool { state.withLock { $0.optedIn } }

    public var isPaused: Bool { state.withLock { !$0.pauses.isEmpty } }

    public var bufferedEventCount: Int { state.withLock { $0.buffer.count } }

    /// Whether all recording gates currently pass (opted in, not paused, signed in, active Faro session, not declined/capped).
    public var canRecord: Bool {
        guard let scheme = configuration.ingestURL.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let token = configuration.accessTokenProvider(), !token.isEmpty,
              let sid = sessionIDProvider(), !sid.isEmpty else {
            return false
        }
        return state.withLock { state in
            guard state.optedIn, state.pauses.isEmpty, !state.declined.contains(sid) else { return false }
            if let grant = state.grants[sid], grant.bytesSent >= grant.maxSessionBytes { return false }
            return true
        }
    }

    public func setOptIn(_ enabled: Bool) {
        defaults.set(enabled, forKey: configuration.optInKey)
        let shouldNotify = state.withLock { state -> Bool in
            state.optedIn = enabled
            if !enabled {
                Self.clearPending(&state)
                Self.resetAllSessions(&state)
                return false
            }
            return state.pauses.isEmpty
        }
        if shouldNotify { notifyReady() }
    }

    public func pause(_ reason: String) {
        let shouldFlush = state.withLock { state -> Bool in
            let wasActive = state.pauses.isEmpty
            state.pauses.insert(reason)
            return wasActive && (!state.buffer.isEmpty || !state.sealedBatches.isEmpty)
        }
        if shouldFlush {
            Task { [self] in await flush() }
        }
    }

    public func resume(_ reason: String) {
        let shouldNotify = state.withLock { state -> Bool in
            state.pauses.remove(reason)
            return state.optedIn && state.pauses.isEmpty
        }
        if shouldNotify { notifyReady() }
    }

    /// Immediately stops capture, clears upload credentials, and discards any unsent buffer.
    public func onSignOut() {
        state.withLock { state in
            Self.clearPending(&state)
            Self.resetAllSessions(&state)
        }
    }

    /// Flushes buffered events and returns the active Faro `sessionId` if at least one chunk was uploaded.
    public func activeSessionId() async -> String? {
        let candidate = state.withLock { state -> String? in
            guard let sid = state.sessionID, state.optedIn, !state.declined.contains(sid) else { return nil }
            return sid
        }
        guard let sid = candidate else { return nil }
        await flush()
        return state.withLock { state in
            guard state.optedIn, state.sessionID == sid, !state.declined.contains(sid),
                  let grant = state.grants[sid], grant.seq > 0 else { return nil }
            return sid
        }
    }

    /// Installs an internal observer invoked when recording gates open (e.g. opt-in enabled, resume, foreground).
    public func setReadyObserver(_ observer: (@Sendable () -> Void)?) {
        state.withLock { $0.readyObserver = observer }
    }

    /// Nudges the client to ensure a session handshake when gates allow (called on foreground).
    public func startSessionIfReady() {
        notifyReady()
    }

    // MARK: - Recording

    /// Deduplicates, encodes, and buffers a wireframe snapshot when all gates pass.
    public func recordSnapshot(_ snapshot: WireframeSnapshot) {
        guard let token = configuration.accessTokenProvider(), !token.isEmpty,
              let sid = sessionIDProvider(), !sid.isEmpty else {
            return
        }

        let action = state.withLock { state -> (flushNow: Bool, armDelay: Bool) in
            guard state.optedIn, state.pauses.isEmpty, !state.declined.contains(sid) else {
                return (false, false)
            }
            if state.sessionID != sid {
                Self.rotateSession(to: sid, in: &state)
            }
            if let grant = state.grants[sid], grant.bytesSent >= grant.maxSessionBytes {
                return (false, false)
            }

            let theme = configuration.resolveTheme(detected: snapshot.theme)
            let fingerprint = WireframeFingerprint(snapshot, theme: theme)
            guard fingerprint != state.lastFingerprint else { return (false, false) }

            let viewport = Viewport(width: snapshot.viewportWidth, height: snapshot.viewportHeight)
            let needsMeta = !state.hasMetaInSession || state.lastViewport != viewport
            var newEvents: [RrwebEvent] = []
            if needsMeta {
                newEvents.append(encoder.encodeMeta(timestampMs: snapshot.timestampMs, width: snapshot.viewportWidth,
                                                    height: snapshot.viewportHeight, screenName: snapshot.screenName))
            }
            let encoded = encoder.encodeFullSnapshot(snapshot, theme: theme)
            newEvents.append(encoded.event)

            guard let encodedPayloads = try? newEvents.map({ try JSONEncoder().encode($0) }) else {
                return (false, false)
            }

            state.lastSnapshot = snapshot
            state.lastFingerprint = fingerprint
            state.lastViewport = viewport
            state.lastNodeIDMap = encoded.nodeIDMap
            state.lastBodyNodeID = encoded.bodyNodeID
            state.hasMetaInSession = true

            Self.append(encodedPayloads, to: &state)
            if state.bufferBytes > configuration.maxBufferBytes {
                state.declined.insert(sid)
                Self.clearPending(&state)
                Self.resetCurrentSession(&state)
                state.grants.removeValue(forKey: sid)
                return (false, false)
            }
            if state.bufferBytes >= configuration.flushBytes || !state.sealedBatches.isEmpty {
                return (true, false)
            }
            _ = Self.enqueueHandshakeIfNeeded(for: sid, client: self, in: &state)
            return (false, state.flushTimer == nil)
        }

        if action.flushNow {
            Task { [self] in await flush() }
        } else if action.armDelay {
            armFlushTimer()
        }
    }

    /// Encodes and buffers touch interactions against the latest captured wireframe snapshot.
    public func recordTouch(x: Double, y: Double, timestampMs: Int64? = nil) {
        let ts = timestampMs ?? Int64((now().timeIntervalSince1970 * 1000).rounded())
        recordInteraction { state in
            let hitID = state.lastSnapshot?.hitTest(x: x, y: y)?.id
            let touch = WireframeTouch(timestampMs: ts, x: x, y: y, targetNodeID: hitID)
            return encoder.encodeTouch(touch, nodeIDMap: state.lastNodeIDMap, fallbackNodeID: state.lastBodyNodeID)
        }
    }

    /// Encodes and buffers what fingers did, in order.
    public func recordPointers(_ pointers: [WireframePointerEvent]) {
        recordInteraction { state in
            pointers.compactMap { pointer in
                // A path has no element: it crosses many
                let hit = pointer.action == .move ? nil : pointer.points.last.flatMap { state.lastSnapshot?.hitTest(x: $0.x, y: $0.y)?.id }
                return encoder.encodePointer(pointer, nodeID: hit.flatMap { state.lastNodeIDMap[$0] } ?? state.lastBodyNodeID)
            }
        }
    }

    /// Whether the latest captured snapshot has a text field there
    public func isInput(x: Double, y: Double) -> Bool {
        state.withLock { $0.lastSnapshot?.hasInput(x: x, y: y) ?? false }
    }

    private func recordInteraction(_ encode: @Sendable (State) -> [RrwebEvent]) {
        guard let token = configuration.accessTokenProvider(), !token.isEmpty,
              let sid = sessionIDProvider(), !sid.isEmpty else {
            return
        }

        let action = state.withLock { state -> (flushNow: Bool, armDelay: Bool) in
            guard state.optedIn, state.pauses.isEmpty, !state.declined.contains(sid),
                  state.sessionID == sid, state.hasMetaInSession else {
                return (false, false)
            }
            if let grant = state.grants[sid], grant.bytesSent >= grant.maxSessionBytes {
                return (false, false)
            }
            let events = encode(state)
            guard let payloads = try? events.map({ try JSONEncoder().encode($0) }) else {
                return (false, false)
            }
            Self.append(payloads, to: &state)
            if state.bufferBytes > configuration.maxBufferBytes {
                state.declined.insert(sid)
                Self.clearPending(&state)
                Self.resetCurrentSession(&state)
                state.grants.removeValue(forKey: sid)
                return (false, false)
            }
            if state.bufferBytes >= configuration.flushBytes { return (true, false) }
            return (false, state.flushTimer == nil)
        }

        if action.flushNow {
            Task { [self] in await flush() }
        } else if action.armDelay {
            armFlushTimer()
        }
    }

    // MARK: - Flush and upload

    /// Uploads all sealed and buffered events, waiting for any active drain to complete first.
    public func flush() async {
        while true {
            let (task, isOwner) = state.withLock { state -> (Task<Void, Never>, Bool) in
                if let running = state.activeDrain { return (running, false) }
                let task = Task { [self] in await drain() }
                state.activeDrain = task
                return (task, true)
            }
            await task.value
            if isOwner { return }
        }
    }

    private func drain() async {
        while let work = takeNextFlushWork() {
            switch work {
            case .sealed(let batch):
                await uploadBatch(events: batch.events, sessionID: batch.sessionID, isCurrentSession: false)
                state.withLock { state in
                    if state.sessionID != batch.sessionID {
                        state.grants.removeValue(forKey: batch.sessionID)
                    }
                }
            case .current(let sid, let events):
                await uploadBatch(events: events, sessionID: sid, isCurrentSession: true)
            }
        }
    }

    private func takeNextFlushWork() -> FlushWork? {
        state.withLock { state in
            if !state.sealedBatches.isEmpty {
                return .sealed(state.sealedBatches.removeFirst())
            }
            guard state.optedIn, let sid = state.sessionID, !state.buffer.isEmpty, !state.declined.contains(sid) else {
                state.activeDrain = nil
                return nil
            }
            state.flushTimer?.cancel()
            state.flushTimer = nil
            let events = state.buffer
            state.buffer = []
            state.bufferBytes = 0
            return .current(sessionID: sid, events: events)
        }
    }

    private func uploadBatch(events: [Data], sessionID sid: String, isCurrentSession: Bool) async {
        guard var grant = await ensureHandshake(for: sid, forceRefresh: false) else { return }

        var queue = [events]
        while !queue.isEmpty {
            let chunkEvents = queue.removeFirst()
            guard let jsonData = Self.joinJSONEvents(chunkEvents),
                  let jsonText = String(data: jsonData, encoding: .utf8),
                  ReplayTripwire.isValidChunkJSON(jsonText) else {
                markDeclined(sid)
                return
            }
            guard let gzipped = try? ReplayGzip.compress(jsonData) else { return }
            if gzipped.count > grant.maxChunkBytes {
                if chunkEvents.count > 1 {
                    let mid = chunkEvents.count / 2
                    queue.insert(Array(chunkEvents[mid...]), at: 0)
                    queue.insert(Array(chunkEvents[..<mid]), at: 0)
                    continue
                }
                markDeclined(sid)
                return
            }
            if grant.bytesSent + gzipped.count > grant.maxSessionBytes {
                markDeclined(sid)
                return
            }

            let status = await sendChunk(gzipped, seq: grant.seq, sessionID: sid, grant: &grant)
            switch status {
            case 200..<300:
                grant.seq += 1
                grant.bytesSent += gzipped.count
                let updatedGrant = grant
                state.withLock { state in
                    state.grants[sid] = updatedGrant
                    if updatedGrant.bytesSent >= updatedGrant.maxSessionBytes {
                        state.declined.insert(sid)
                    }
                }
            case 401, 403, 413, 422, 429:
                markDeclined(sid)
                return
            default:
                if isCurrentSession, grant.seq == 0 {
                    state.withLock { state in
                        guard state.sessionID == sid else { return }
                        state.hasMetaInSession = false
                        state.lastFingerprint = nil
                    }
                }
                return
            }
        }
    }

    private func sendChunk(_ body: Data, seq: Int, sessionID sid: String, grant: inout SessionGrant) async -> Int {
        guard let url = Self.chunkURL(from: configuration.ingestURL, seq: seq) else { return 400 }
        let sendWithToken = { (uploadToken: String) async throws -> ReplayHTTPResponse in
            let headers = [
                "Authorization": "Replay \(uploadToken)",
                "Content-Type": "application/octet-stream",
            ]
            return try await self.transport.post(body, to: url, headers: headers)
        }
        do {
            var response = try await sendWithToken(grant.token)
            if response.status == 401 {
                if let refreshed = await ensureHandshake(for: sid, forceRefresh: true) {
                    grant.token = refreshed.token
                    grant.expiresAt = refreshed.expiresAt
                    response = try await sendWithToken(grant.token)
                }
            }
            return response.status
        } catch {
            return 0
        }
    }

    private func ensureHandshake(for sid: String, forceRefresh: Bool) async -> SessionGrant? {
        let currentDate = now()
        enum Action {
            case alreadyValid(SessionGrant)
            case declined
            case join(Task<SessionGrant?, Never>)
        }
        let action = state.withLock { state -> Action in
            guard state.optedIn, !state.declined.contains(sid) else { return .declined }
            if !forceRefresh {
                if let grant = state.grants[sid], currentDate < grant.expiresAt.addingTimeInterval(-60) {
                    return .alreadyValid(grant)
                }
                if let existing = state.handshakeTasks[sid] { return .join(existing.task) }
            }
            let id = UUID()
            let task = Task { [self] in await runHandshake(for: sid, attemptID: id) }
            state.handshakeTasks[sid] = HandshakeEntry(id: id, task: task)
            return .join(task)
        }
        switch action {
        case .alreadyValid(let grant):
            return grant
        case .declined:
            return nil
        case .join(let task):
            return await task.value
        }
    }

    private func runHandshake(for sid: String, attemptID: UUID) async -> SessionGrant? {
        let grant = await performHandshake(for: sid, attemptID: attemptID)
        state.withLock { state in
            if state.handshakeTasks[sid]?.id == attemptID {
                state.handshakeTasks.removeValue(forKey: sid)
            }
        }
        return grant
    }

    private func performHandshake(for sid: String, attemptID: UUID) async -> SessionGrant? {
        guard !Task.isCancelled,
              let accessToken = configuration.accessTokenProvider(), !accessToken.isEmpty,
              let meta = metadataProvider(),
              state.withLock({ $0.optedIn && !$0.declined.contains(sid) && $0.handshakeTasks[sid]?.id == attemptID }) else {
            return nil
        }
        let url = configuration.ingestURL.appending(path: "session")
        let requestBody = SessionRequest(sessionId: sid, app: meta.app, version: meta.version, platform: meta.platform, environment: meta.environment,
                                         formFactor: configuration.device?.formFactor.rawValue, screenShape: configuration.device?.screenShape?.rawValue)
        guard let encoded = try? JSONEncoder().encode(requestBody) else { return nil }
        let headers = [
            "Authorization": "Bearer \(accessToken)",
            "Content-Type": "application/json",
        ]
        let response: ReplayHTTPResponse
        do {
            response = try await transport.post(encoded, to: url, headers: headers)
        } catch {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        guard (200..<300).contains(response.status),
              let parsed = try? JSONDecoder().decode(SessionResponse.self, from: response.body) else {
            if response.status == 403 { markDeclined(sid) }
            return nil
        }
        guard parsed.record, let uploadToken = parsed.token, !uploadToken.isEmpty else {
            markDeclined(sid)
            return nil
        }
        let expiresAt = parsed.expiresAt.map { Date(timeIntervalSince1970: $0) } ?? now().addingTimeInterval(3600)
        let outcome = state.withLock { state -> (grant: SessionGrant, announce: Bool)? in
            guard state.optedIn, !state.declined.contains(sid), state.handshakeTasks[sid]?.id == attemptID else { return nil }
            let previous = state.grants[sid]
            let grant = SessionGrant(
                token: uploadToken,
                expiresAt: expiresAt,
                maxSessionBytes: (parsed.maxSessionBytes ?? 0) > 0 ? (parsed.maxSessionBytes ?? 5 * 1024 * 1024) : (previous?.maxSessionBytes ?? 5 * 1024 * 1024),
                maxChunkBytes: (parsed.maxChunkBytes ?? 0) > 0 ? (parsed.maxChunkBytes ?? 256 * 1024) : (previous?.maxChunkBytes ?? 256 * 1024),
                bytesSent: max(previous?.bytesSent ?? 0, max(0, parsed.bytesUsed ?? 0)),
                seq: max(previous?.seq ?? 0, max(0, parsed.nextSeq ?? 0))
            )
            state.grants[sid] = grant
            let shouldAnnounce = state.announcedSessions.insert(sid).inserted
            return (grant, shouldAnnounce)
        }
        guard let outcome else { return nil }
        if outcome.announce {
            onSessionStarted(sid)
        }
        return outcome.grant
    }

    // MARK: - Helpers

    private func notifyReady() {
        guard canRecord else { return }
        let observer = state.withLock { $0.readyObserver }
        observer?()
        if let sid = sessionIDProvider(), !sid.isEmpty {
            state.withLock { state in
                _ = Self.enqueueHandshakeIfNeeded(for: sid, client: self, in: &state)
            }
        }
    }

    private static func enqueueHandshakeIfNeeded(for sid: String, client: ReplayClient, in state: inout State) -> Bool {
        guard state.optedIn, !state.declined.contains(sid), state.grants[sid] == nil, state.handshakeTasks[sid] == nil else {
            return false
        }
        let id = UUID()
        let task = Task { [client] in await client.runHandshake(for: sid, attemptID: id) }
        state.handshakeTasks[sid] = HandshakeEntry(id: id, task: task)
        return true
    }

    private func armFlushTimer() {
        let delay = max(0.01, configuration.flushDelay)
        let timer = Task { [self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await flush()
        }
        state.withLock { state in
            if state.flushTimer == nil, !state.buffer.isEmpty {
                state.flushTimer = timer
            } else {
                timer.cancel()
            }
        }
    }

    private func markDeclined(_ sid: String) {
        state.withLock { state in
            state.declined.insert(sid)
            state.grants.removeValue(forKey: sid)
            state.handshakeTasks.removeValue(forKey: sid)
            if state.sessionID == sid {
                Self.clearPending(&state)
                Self.resetCurrentSession(&state)
            }
        }
    }

    private static func rotateSession(to newSID: String, in state: inout State) {
        if let oldSID = state.sessionID, !state.buffer.isEmpty, !state.declined.contains(oldSID) {
            state.sealedBatches.append(SealedBatch(sessionID: oldSID, events: state.buffer))
        }
        Self.clearPending(&state)
        Self.resetCurrentSession(&state)
        state.sessionID = newSID
    }

    private static func append(_ payloads: [Data], to state: inout State) {
        for payload in payloads {
            let overhead = state.buffer.isEmpty ? 2 : 1
            state.buffer.append(payload)
            state.bufferBytes += payload.count + overhead
        }
    }

    private static func clearPending(_ state: inout State) {
        state.flushTimer?.cancel()
        state.flushTimer = nil
        state.buffer.removeAll()
        state.bufferBytes = 0
    }

    private static func resetCurrentSession(_ state: inout State) {
        state.sessionID = nil
        state.lastSnapshot = nil
        state.lastFingerprint = nil
        state.lastViewport = nil
        state.lastNodeIDMap = [:]
        state.lastBodyNodeID = -1
        state.hasMetaInSession = false
    }

    private static func resetAllSessions(_ state: inout State) {
        Self.resetCurrentSession(&state)
        state.sealedBatches.removeAll()
        state.grants.removeAll()
        for entry in state.handshakeTasks.values { entry.task.cancel() }
        state.handshakeTasks.removeAll()
    }

    private static func joinJSONEvents(_ events: [Data]) -> Data? {
        guard !events.isEmpty else { return nil }
        var out = Data([0x5b]) // "["
        for (index, item) in events.enumerated() {
            if index > 0 { out.append(0x2c) } // ","
            out.append(item)
        }
        out.append(0x5d) // "]"
        return out
    }

    static func chunkURL(from ingestURL: URL, seq: Int) -> URL? {
        let base = ingestURL.appending(path: "chunk")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "seq", value: String(seq)))
        components.queryItems = items
        return components.url
    }
}
