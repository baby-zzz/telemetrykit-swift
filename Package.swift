// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "telemetrykit-swift",
    platforms: [.iOS(.v17), .macOS(.v14), .watchOS(.v10)],
    products: [
        .library(name: "TelemetryKit", targets: ["TelemetryKit"]),
        .library(name: "TelemetryKitAutoInstrumentation", targets: ["TelemetryKitAutoInstrumentation"]),
    ],
    targets: [
        .target(name: "TelemetryKit"),
        .target(name: "TelemetryKitAutoInstrumentation", dependencies: ["TelemetryKit"]),
        .testTarget(name: "TelemetryKitTests", dependencies: ["TelemetryKit"]),
        .testTarget(name: "TelemetryKitAutoInstrumentationTests", dependencies: ["TelemetryKitAutoInstrumentation", "TelemetryKit"]),
    ],
    swiftLanguageModes: [.v6]
)
