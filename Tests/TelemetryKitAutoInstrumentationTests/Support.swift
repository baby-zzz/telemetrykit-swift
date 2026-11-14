import Foundation
import TelemetryKit

struct NullTransport: TelemetryTransport {
    func post(_ body: Data, to url: URL) async throws -> TelemetryResponse { TelemetryResponse(status: 200) }
}

/// A started client whose queue can be read back through its pending file
final class TestTelemetry {
    let client: TelemetryClient
    let store: URL

    init(consent: Bool = true, remote: TelemetryClient.RemoteGate = .unknown) {
        store = FileManager.default.temporaryDirectory.appending(path: "tk-auto-\(UUID().uuidString).json")
        let configuration = TelemetryClient.Configuration(
            endpoint: URL(string: "https://c.test/collect")!,
            app: FaroMeta.App(name: "t", namespace: "ios", version: "1", environment: "test", bundleId: "t"),
            browser: .describing(name: "T", version: "1", osName: "iOS", language: "en", mobile: true),
            eventDomain: "ios", consentKey: "c", debugOverrideKey: "d", sessionKey: "s-\(UUID().uuidString)", release: true)
        let defaults = UserDefaults(suiteName: "tk-auto-\(UUID().uuidString)") ?? .standard
        client = TelemetryClient(configuration: configuration, transport: NullTransport(), defaults: defaults, storeURL: store, consent: consent)
        client.setRemote(remote)
        Telemetry.install(client)
    }

    deinit {
        Telemetry.install(nil)
        try? FileManager.default.removeItem(at: store)
    }

    /// Everything queued, as the persisted JSON text
    var queued: String {
        client.persist()
        return (try? String(contentsOf: store, encoding: .utf8)) ?? ""
    }

    func count(_ needle: String) -> Int {
        queued.components(separatedBy: needle).count - 1
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
