// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .strictMemorySafety(),
    .unsafeFlags(["-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "200"]),
    .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error),
    .treatWarning("StrictLanguageFeatures", as: .error),
]
let softDeprecations: SwiftSetting = .unsafeFlags(["-warn-soft-deprecated"])
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]
let privateFrameworks: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-F/System/Library/PrivateFrameworks"])]

// --- [MODELS] --------------------------------------------------------------------------

let modules: [Target] = [

    // --- [DATA]

    .target(name: "Encoding", path: "libs/swift/data/Encoding"),

    // --- [NETWORK]

    .target(
        name: "RPC",
        dependencies: [
            "Concurrency", "Encoding", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tracing", package: "swift-distributed-tracing"),
            .product(name: "W3CTraceContext", package: "swift-w3c-trace-context"),
        ],
        path: "libs/swift/network/RPC",
    ),

    // --- [SYSTEM]

    .target(name: "Concurrency", path: "libs/swift/system/Concurrency"),
    .target(
        name: "Files",
        dependencies: [
            "Concurrency", "Encoding", "SPI", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
        ],
        path: "libs/swift/system/Files",
    ),
    .target(
        name: "Processes",
        dependencies: [
            "Concurrency", "Encoding", "SPI", .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/system/Processes",
        linkerSettings: [.linkedLibrary("bsm")],
    ),
    .target(
        name: "Diagnostics",
        dependencies: [
            "CodeSigning", "Concurrency", "Encoding", "Files", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/system/Diagnostics",
    ),
    .target(
        name: "Host",
        dependencies: [
            "Encoding", "Processes", "SPI", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"),
        ],
        path: "libs/swift/system/Host",
    ),

    // --- [OBSERVABILITY]

    .target(
        name: "Telemetry",
        dependencies: [
            "Applications", "Diagnostics", "Encoding", "Files", "Host", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Configuration", package: "swift-configuration"),
            .product(name: "CoreMetrics", package: "swift-metrics"), .product(name: "Instrumentation", package: "swift-distributed-tracing"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OTel", package: "swift-otel"), .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Tracing", package: "swift-distributed-tracing"),
        ],
        path: "libs/swift/observability/Telemetry",
    ),

    // --- [MACOS]

    .systemLibrary(name: "SPI", path: "libs/swift/macos/SPI"),
    .target(
        name: "CodeSigning",
        dependencies: ["Encoding", "Processes", .product(name: "CasePaths", package: "swift-case-paths")],
        path: "libs/swift/macos/CodeSigning",
    ),
    .target(
        name: "Keychain",
        dependencies: ["Encoding", .product(name: "CasePaths", package: "swift-case-paths")],
        path: "libs/swift/macos/Keychain",
    ),
    .target(
        name: "Privacy",
        dependencies: ["Encoding", "Host", "Processes", "SPI", .product(name: "CasePaths", package: "swift-case-paths")],
        path: "libs/swift/macos/Privacy",
        linkerSettings: privateFrameworks,
    ),
    .target(
        name: "Applications",
        dependencies: [
            "CodeSigning", "Encoding", "Files", "Processes",
            .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Configuration", package: "swift-configuration"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Sparkle", package: "Sparkle"),
        ],
        path: "libs/swift/macos/Applications",
    ),
    .target(
        name: "Launchd",
        dependencies: [
            "Applications", "CodeSigning", "Encoding", "Files", .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "Configuration", package: "swift-configuration"), .product(name: "Logging", package: "swift-log"),
        ],
        path: "libs/swift/macos/Launchd",
    ),
    .target(
        name: "AppleEvents",
        dependencies: [
            "Encoding", "Files", "Processes", .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/macos/AppleEvents",
    ),
    .target(
        name: "Automation",
        dependencies: [
            "AppleEvents", "Applications", "CodeSigning", "Concurrency", "Diagnostics", "DocumentRecognition", "Encoding", "Files", "Host", "Privacy", "Processes", "SPI", "Telemetry",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/macos/Automation",
        linkerSettings: privateFrameworks,
    ),
    .target(
        name: "AutomationServer",
        dependencies: [
            "AppleEvents", "Applications", "Automation", "Diagnostics", "Encoding", "Host", "Launchd", "Privacy", "Processes", "RPC", "Telemetry",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Tracing", package: "swift-distributed-tracing"), .product(name: "UnixSignals", package: "swift-service-lifecycle"),
        ],
        path: "libs/swift/macos/AutomationServer",
    ),
]
let sharedLibraries: [Target] = [
    .target(
        name: "DocumentRecognition",
        dependencies: ["Encoding", .product(name: "OrderedCollections", package: "swift-collections")],
        path: "libs/swift/macos/DocumentRecognition",
    )
]
let userInterface: [Target] = [
    .target(
        name: "Interface",
        dependencies: [
            "Files", "Host", "Windowing", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "HeapModule", package: "swift-collections"),
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/ui/Interface",
        resources: [.process("Graphics/refraction.metal"), .process("Localizable.xcstrings")],
    ),
    .target(name: "Windowing", dependencies: ["Host"], path: "libs/swift/ui/Windowing"),
]
let applications: [Target] = [
    .target(
        name: "Atelier",
        dependencies: ["Applications", "AutomationServer"],
        path: "products/apps/adobe/atelier",
        exclude: ["Atelier.xcodeproj", "Info.plist", "icons", "server"],
    ),
    .target(
        name: "Relay",
        dependencies: [
            "Applications", "Concurrency", "Encoding", "Files", "Interface", "Processes", "RPC", "Telemetry", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Sparkle", package: "Sparkle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tracing", package: "swift-distributed-tracing"),
        ],
        path: "products/macos/relay",
        exclude: ["AGENTS.md", "CLAUDE.md", "Helpers", "Relay.xcodeproj", "icons"],
        resources: [.process("Assets.xcassets")],
        swiftSettings: [.defaultIsolation(MainActor.self)],
    ),
    .target(
        name: "Rasad",
        dependencies: ["AutomationServer"],
        path: "products/macos/rasad",
        exclude: ["Rasad.xcodeproj", "icons", "server"],
    ),
]
let tests: [Target] = [
    .testTarget(
        name: "InterfaceTests",
        dependencies: ["Interface", .product(name: "OrderedCollections", package: "swift-collections")],
        path: "tests/libs/swift/ui/Interface",
    ),
    .testTarget(
        name: "EncodingTests",
        dependencies: [
            "Encoding", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based"),
        ],
        path: "tests/libs/swift/data/Encoding",
    ),
    .testTarget(
        name: "RPCTests",
        dependencies: [
            "Encoding", "RPC", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/network/RPC",
    ),
    .testTarget(
        name: "ConcurrencyTests",
        dependencies: ["Concurrency", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/system/Concurrency",
    ),
    .testTarget(
        name: "FilesTests",
        dependencies: ["Files", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Logging", package: "swift-log")],
        path: "tests/libs/swift/system/Files",
    ),
    .testTarget(
        name: "ProcessesTests",
        dependencies: ["CodeSigning", "Processes", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Subprocess", package: "swift-subprocess")],
        path: "tests/libs/swift/system/Processes",
    ),
    .testTarget(name: "DiagnosticsTests", dependencies: ["Diagnostics", "Processes", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/system/Diagnostics"),
    .testTarget(name: "DiagnosticsPerformanceTests", dependencies: ["Diagnostics"], path: "tests/libs/swift/system/DiagnosticsPerformance"),
    .testTarget(name: "HostTests", dependencies: ["Host", "Processes", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/system/Host"),
    .testTarget(
        name: "TelemetryTests",
        dependencies: [
            "Applications", "Encoding", "Files", "Telemetry", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "InMemoryLogging", package: "swift-log"),
            .product(name: "InMemoryTracing", package: "swift-distributed-tracing"), .product(name: "Instrumentation", package: "swift-distributed-tracing"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OTel", package: "swift-otel"),
        ],
        path: "tests/libs/swift/observability/Telemetry",
    ),
    .testTarget(
        name: "ApplicationsTests",
        dependencies: ["Applications", .product(name: "InMemoryLogging", package: "swift-log"), .product(name: "Logging", package: "swift-log")],
        path: "tests/libs/swift/macos/Applications",
    ),
    .testTarget(
        name: "AppleEventsTests",
        dependencies: [
            "AppleEvents", "Encoding", .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"),
        ],
        path: "tests/libs/swift/macos/AppleEvents",
    ),
    .testTarget(
        name: "AutomationTests",
        dependencies: [
            "AppleEvents", "Applications", "Automation", "AutomationServer", "Diagnostics", "DocumentRecognition", "Encoding", "Host", "Processes", "RPC",
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based"), .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "tests/libs/swift/macos/Automation",
    ),
    .testTarget(name: "AutomationPerformanceTests", dependencies: ["Automation"], path: "tests/libs/swift/macos/AutomationPerformance"),
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "Rasm",
    defaultLocalization: "en",
    platforms: [.macOS(.v27)],
    products: (userInterface + applications).map { module in .library(name: module.name, targets: [module.name]) }
        + sharedLibraries.map { module in .library(name: module.name, type: .dynamic, targets: [module.name]) },
    dependencies: [

        // --- [LANGUAGE]

        .package(url: "https://github.com/apple/swift-algorithms", from: "1.2.1"),
        .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.7"),
        .package(url: "https://github.com/pointfreeco/swift-case-paths", from: "1.10.0"),
        .package(url: "https://github.com/apple/swift-collections", from: "1.7.7"),

        // --- [SYSTEM]

        .package(url: "https://github.com/apple/swift-configuration", from: "1.6.0", traits: [.defaults, "PropertyList", "Reloading", "Logging"]),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.13.0"),
        .package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.3"),

        // --- [OBSERVABILITY]

        .package(url: "https://github.com/apple/swift-distributed-tracing", from: "1.8.0"),
        .package(url: "https://github.com/apple/swift-log", from: "1.17.2"),
        .package(url: "https://github.com/apple/swift-metrics", from: "2.13.1"),
        .package(url: "https://github.com/swift-otel/swift-otel", from: "1.6.1", traits: ["OTLPHTTP"]),
        .package(url: "https://github.com/swift-otel/swift-otel-semantic-conventions", .upToNextMinor(from: "1.44.0"), traits: [.defaults, "Experimental"]),
        .package(url: "https://github.com/swift-otel/swift-w3c-trace-context", from: "1.0.0"),

        // --- [DISTRIBUTION]

        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0-beta.2"),

        // --- [TESTING]

        .package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.1.1"),
        .package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"),
        .package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.2"),
        .package(url: "https://github.com/x-sheep/swift-property-based", from: "2.1.0"),
    ],
    targets: modules + sharedLibraries + userInterface + applications + tests,
)

for target: Target in package.targets where target.type != .system {
    target.swiftSettings = swiftSettings + (target.resources == nil ? [softDeprecations] : []) + (target.swiftSettings ?? [])
    target.linkerSettings = linkerSettings + (target.linkerSettings ?? [])
    target.dependencies += target.type == .test ? [.product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")] : []
}
