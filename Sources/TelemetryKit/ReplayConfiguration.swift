import Foundation

/// Visual theme of the app while a wireframe snapshot was captured.
public enum ReplayTheme: String, Sendable {
    case light
    case dark
}

/// How the replay theme is chosen when the app does not supply one through `ReplayConfiguration.themeProvider`.
public enum ReplayThemeMode: Sendable {
    /// Use the theme the companion detected from the window's trait collection (light when unknown).
    case system
    case light
    case dark
}

/// The recording device, sent when a replay session starts: the player draws a matching frame around the replay.
public struct ReplayDevice: Equatable, Sendable {
    public enum FormFactor: String, Sendable { case phone, tablet, watch, desktop }
    public enum ScreenShape: String, Sendable { case round, square }

    public var formFactor: FormFactor
    public var screenShape: ScreenShape?

    public init(formFactor: FormFactor, screenShape: ScreenShape? = nil) {
        self.formFactor = formFactor
        self.screenShape = screenShape
    }

    /// The Apple Watch in an app built for it; nil elsewhere
    public static var current: ReplayDevice? {
        #if os(watchOS)
        ReplayDevice(formFactor: .watch, screenShape: .square)
        #else
        nil
        #endif
    }
}

/// Configuration for `TelemetryReplay` and `ReplayClient`.
public struct ReplayConfiguration: Sendable {
    public var ingestURL: URL
    public var optInKey: String = "session_replay_opt_in"
    public var optInDefault: Bool = false
    public var accessTokenProvider: @Sendable () -> String?
    public var safeLabels: Set<String> = []
    public var blockedIdentifiers: Set<String> = []
    /// Which node identifiers (accessibility identifiers, `telemetryReplay(id:)`) reach the recording as `data-tk-id`.
    /// Default `.none`: every id is `[masked]`. List the constant ids your player assets match with
    /// `.allowList(literals:templates:)` (a template match is recorded as the template). `.automatic` is not safe here: it
    /// cannot tell a one-word name (`alert-cry-Nursery`) from a constant.
    public var replayIds: ElementIds = .none
    /// Identifiers (accessibility identifiers, `telemetryReplay(id:)`) whose text is recorded unmasked: the text of an element
    /// whose identifier matches, and of its descendants, skips the `safeLabels` check. Constants and `prefix-*` templates
    /// (`.allowList(literals:templates:)`; `.automatic` and `.none` list nothing). List only fields whose text can never be user
    /// data (a language's own name, a fixed plan name). Never overrides `blockedIdentifiers` or blocked markers, and text
    /// input (text fields, text views, secure and search fields) is never unmasked, whatever its id.
    public var unmaskedIdentifiers: ElementIds = .none
    public var captureInterval: TimeInterval = 0.5
    public var flushDelay: TimeInterval = 10
    public var flushBytes: Int = 64 * 1024
    public var maxBufferBytes: Int = 1024 * 1024
    /// Theme used when `themeProvider` returns nil. `.system` follows the detected theme.
    public var defaultTheme: ReplayThemeMode = .system
    /// Optional mapping from the app's own light/dark theme. Called for every snapshot, on an arbitrary queue.
    public var themeProvider: (@Sendable () -> ReplayTheme?)?
    /// A snapshot is captured once the UI has not changed for this long (a screen transition or crossfade is over by then).
    public var settleDelay: TimeInterval = 0.25
    /// Longest wait after the first unsettled change before a snapshot is captured anyway (continuous animation or updates).
    public var maxSettleWait: TimeInterval = 1.0
    /// What the recording device is (default: a watch in a watchOS app, not said elsewhere).
    public var device: ReplayDevice? = .current

    public init(ingestURL: URL, optInKey: String = "session_replay_opt_in", optInDefault: Bool = false,
                accessTokenProvider: @escaping @Sendable () -> String?, safeLabels: Set<String> = [],
                blockedIdentifiers: Set<String> = [], replayIds: ElementIds = .none, unmaskedIdentifiers: ElementIds = .none,
                captureInterval: TimeInterval = 0.5,
                flushDelay: TimeInterval = 10, flushBytes: Int = 64 * 1024, maxBufferBytes: Int = 1024 * 1024,
                defaultTheme: ReplayThemeMode = .system, themeProvider: (@Sendable () -> ReplayTheme?)? = nil,
                settleDelay: TimeInterval = 0.25, maxSettleWait: TimeInterval = 1.0,
                device: ReplayDevice? = .current) {
        self.ingestURL = ingestURL
        self.optInKey = optInKey
        self.optInDefault = optInDefault
        self.accessTokenProvider = accessTokenProvider
        self.safeLabels = safeLabels
        self.blockedIdentifiers = blockedIdentifiers
        self.replayIds = replayIds
        self.unmaskedIdentifiers = unmaskedIdentifiers
        self.captureInterval = captureInterval
        self.flushDelay = flushDelay
        self.flushBytes = flushBytes
        self.maxBufferBytes = maxBufferBytes
        self.defaultTheme = defaultTheme
        self.themeProvider = themeProvider
        self.settleDelay = settleDelay
        self.maxSettleWait = maxSettleWait
        self.device = device
    }

    /// Theme for a snapshot: provider result, else `defaultTheme` light/dark, else the detected theme, else light.
    public func resolveTheme(detected: ReplayTheme?) -> ReplayTheme {
        if let provided = themeProvider?() { return provided }
        switch defaultTheme {
        case .light: return .light
        case .dark: return .dark
        case .system: return detected ?? .light
        }
    }
}

/// App identity metadata sent in `POST /session`.
public struct ReplayMetadata: Codable, Equatable, Sendable {
    public var app: String
    public var version: String
    public var platform: String
    public var environment: String

    public init(app: String, version: String, platform: String, environment: String) {
        self.app = app
        self.version = version
        self.platform = platform
        self.environment = environment
    }

    init(configuration: TelemetryClient.Configuration) {
        app = configuration.app.name
        version = configuration.app.version
        let configuredPlatform = configuration.sessionAttributes["platform"] ?? configuration.app.namespace
        platform = configuredPlatform.isEmpty ? (configuration.browser.mobile ? Self.mobilePlatform : "macos") : configuredPlatform
        environment = configuration.app.environment
    }

    private static var mobilePlatform: String {
        #if os(watchOS)
        "watchos"
        #else
        "ios"
        #endif
    }
}

/// HTTP response returned by `ReplayTransport`.
public struct ReplayHTTPResponse: Equatable, Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data = Data()) {
        self.status = status
        self.body = body
    }
}

/// Transport for session replay handshake and gzipped chunk uploads (tests replace it).
public protocol ReplayTransport: Sendable {
    func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> ReplayHTTPResponse
}

/// Ephemeral `URLSession` transport matching `URLSessionTelemetryTransport` isolation guarantees.
public struct URLSessionReplayTransport: ReplayTransport {
    public init() {}

    let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    public func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> ReplayHTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return ReplayHTTPResponse(status: http.statusCode, body: data)
    }
}
