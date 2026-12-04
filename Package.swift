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
let cxxSettings: [CXXSetting] = [
    .define("_LIBCPP_ENABLE_THREAD_SAFETY_ANNOTATIONS"),
    .define("_LIBCPP_HARDENING_MODE", to: "_LIBCPP_HARDENING_MODE_DEBUG", .when(configuration: .debug)),
    .define("_LIBCPP_HARDENING_MODE", to: "_LIBCPP_HARDENING_MODE_EXTENSIVE", .when(configuration: .release)),
    .unsafeFlags([
        "-std=c++26",
        "-fobjc-arc",
        "-Weverything",
        "-Wno-c++98-compat-pedantic",
        "-Wno-missing-include-dirs",
        "-Wno-nullability-extension",
        "-Wno-objc-missing-property-synthesis",
        "-Wno-padded",
        "-Wno-switch-default",
        "-Wno-thread-safety-negative",
        "-Werror",
    ]),
]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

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
            .product(name: "Tracing", package: "swift-distributed-tracing"),
        ],
        path: "libs/swift/network/RPC",
    ),

    // --- [SYSTEM]

    .target(name: "Concurrency", path: "libs/swift/system/Concurrency"),
    .target(
        name: "Files",
        dependencies: [
            "Concurrency", "Encoding", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
        ],
        path: "libs/swift/system/Files",
    ),
    .target(
        name: "Processes",
        dependencies: [
            "Concurrency", "Encoding", "Files", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/system/Processes",
    ),
    .target(
        name: "Diagnostics",
        dependencies: [
            "Concurrency", "Encoding", "Files", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "DequeModule", package: "swift-collections"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/system/Diagnostics",
    ),
    .target(name: "Host", dependencies: ["Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms")], path: "libs/swift/system/Host"),

    // --- [OBSERVABILITY]

    .target(
        name: "Telemetry",
        dependencies: [
            "Diagnostics", "Encoding", "Files", .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Configuration", package: "swift-configuration"),
            .product(name: "CoreMetrics", package: "swift-metrics"), .product(name: "Instrumentation", package: "swift-distributed-tracing"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OTel", package: "swift-otel"), .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "SystemMetrics", package: "swift-system-metrics"),
            .product(name: "Tracing", package: "swift-distributed-tracing"),
        ],
        path: "libs/swift/observability/Telemetry",
    ),

    // --- [DISTRIBUTION]

    .target(name: "Updater", dependencies: ["Processes", .product(name: "Logging", package: "swift-log"), .product(name: "Sparkle", package: "Sparkle")], path: "libs/swift/distribution/Updater"),

    // --- [MACOS]

    .systemLibrary(name: "SPI", path: "libs/swift/macos/SPI"),
    .target(
        name: "CDarwin",
        path: "libs/swift/macos/CDarwin",
        publicHeadersPath: "include",
        cxxSettings: cxxSettings,
        linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("Carbon"), .linkedFramework("Foundation"), .linkedFramework("Security"),
        ],
    ),
    .target(
        name: "CAutomation",
        dependencies: ["SPI"],
        path: "libs/swift/macos/CAutomation",
        publicHeadersPath: "include",
        cSettings: [
            .headerSearchPath("../SPI")
        ],
        cxxSettings: [.headerSearchPath("../SPI")] + cxxSettings,
        linkerSettings: [
            .linkedFramework("Accelerate"), .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("Carbon"), .linkedFramework("CoreGraphics"),
            .linkedFramework("CoreServices"), .linkedFramework("CoreText"), .linkedFramework("Foundation"), .linkedFramework("SkyLight"),
            .unsafeFlags(["-Xlinker", "-F/System/Library/PrivateFrameworks"]),
        ],
    ),
    .target(
        name: "Privacy",
        dependencies: [
            "CDarwin", "Encoding", "Telemetry", .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "Configuration", package: "swift-configuration"),
        ],
        path: "libs/swift/macos/Privacy",
    ),
    .target(
        name: "Launchd",
        dependencies: [
            "CDarwin", "Encoding", "Files", "Processes", "Telemetry", .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "Configuration", package: "swift-configuration"), .product(name: "Logging", package: "swift-log"),
        ],
        path: "libs/swift/macos/Launchd",
    ),
    .target(
        name: "AppleEvents",
        dependencies: [
            "CDarwin", "Encoding", "Privacy", .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/macos/AppleEvents",
    ),
    .target(
        name: "Automation",
        dependencies: [
            "AppleEvents", "CAutomation", "CDarwin", "Concurrency", "Diagnostics", "Encoding", "Files", "Host", "Privacy", "Processes", "Telemetry",
            .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "DequeModule", package: "swift-collections"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/macos/Automation",
        linkerSettings: [.unsafeFlags(["-Xlinker", "-F/System/Library/PrivateFrameworks"])],
    ),
    .target(
        name: "AutomationServer",
        dependencies: [
            "AppleEvents", "Automation", "CDarwin", "Diagnostics", "Encoding", "Host", "Launchd", "Privacy", "Processes", "RPC", "Telemetry", "Updater",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Tracing", package: "swift-distributed-tracing"), .product(name: "UnixSignals", package: "swift-service-lifecycle"),
        ],
        path: "libs/swift/macos/AutomationServer",
    ),
]
let applications: [Target] = [
    .target(
        name: "Atelier",
        dependencies: ["Automation", "AutomationServer"],
        path: "products/apps/adobe/atelier",
        exclude: ["AppIcon.icon", "Atelier.entitlements", "Atelier.xcodeproj", "Info.plist", "server"],
    ),
    .target(
        name: "Relay",
        dependencies: [
            "Concurrency", "Encoding", "Files", "Processes", "RPC", "Telemetry", "Updater", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Sparkle", package: "Sparkle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tracing", package: "swift-distributed-tracing"),
        ],
        path: "products/macos/relay",
        exclude: ["AGENTS.md", "AppIcon.icon", "CLAUDE.md", "Info.plist", "Relay.entitlements", "Relay.xcodeproj"],
        resources: [.process("Assets.xcassets")],
        swiftSettings: [.defaultIsolation(MainActor.self)],
    ),
    .target(
        name: "Rasad",
        dependencies: ["AutomationServer"],
        path: "products/macos/rasad",
        exclude: ["AppIcon.icon", "Info.plist", "Rasad.entitlements", "Rasad.xcodeproj", "server"],
    ),
]
let tests: [Target] = [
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
        dependencies: ["Concurrency", "Files", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Logging", package: "swift-log")],
        path: "tests/libs/swift/system/Files",
    ),
    .testTarget(
        name: "ProcessesTests",
        dependencies: ["Processes", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Subprocess", package: "swift-subprocess")],
        path: "tests/libs/swift/system/Processes",
    ),
    .testTarget(name: "DiagnosticsTests", dependencies: ["Diagnostics", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/system/Diagnostics"),
    .testTarget(name: "DiagnosticsPerformanceTests", dependencies: ["Diagnostics"], path: "tests/libs/swift/system/DiagnosticsPerformance"),
    .testTarget(name: "HostTests", dependencies: ["Host", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/system/Host"),
    .testTarget(
        name: "TelemetryTests",
        dependencies: [
            "Encoding", "Files", "Telemetry", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "InMemoryLogging", package: "swift-log"),
            .product(name: "InMemoryTracing", package: "swift-distributed-tracing"), .product(name: "Instrumentation", package: "swift-distributed-tracing"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OTel", package: "swift-otel"),
        ],
        path: "tests/libs/swift/observability/Telemetry",
    ),
    .testTarget(
        name: "UpdaterTests",
        dependencies: ["Updater", .product(name: "InMemoryLogging", package: "swift-log"), .product(name: "Logging", package: "swift-log")],
        path: "tests/libs/swift/distribution/Updater",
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
            "Automation", "Encoding", "Processes", .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based"), .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "tests/libs/swift/macos/Automation",
    ),
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "Rasm",
    platforms: [.macOS(.v27)],
    products: applications.map { module in .library(name: module.name, targets: [module.name]) },
    dependencies: [

        // --- [LANGUAGE]

        .package(url: "https://github.com/apple/swift-algorithms", from: "1.2.1"),
        .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.7"),
        .package(url: "https://github.com/pointfreeco/swift-case-paths", from: "1.10.0"),
        .package(url: "https://github.com/apple/swift-collections", from: "1.7.6"),

        // --- [SYSTEM]

        .package(url: "https://github.com/apple/swift-configuration", from: "1.5.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.13.0"),
        .package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.2"),

        // --- [OBSERVABILITY]

        .package(url: "https://github.com/apple/swift-distributed-tracing", from: "1.7.4"),
        .package(url: "https://github.com/apple/swift-log", from: "1.17.2"),
        .package(url: "https://github.com/apple/swift-metrics", from: "2.13.1"),
        .package(url: "https://github.com/swift-otel/swift-otel", from: "1.6.1", traits: ["OTLPHTTP"]),
        .package(url: "https://github.com/swift-otel/swift-otel-semantic-conventions", .upToNextMinor(from: "1.44.0"), traits: [.defaults, "Experimental"]),
        .package(url: "https://github.com/apple/swift-system-metrics", from: "1.3.1"),

        // --- [DISTRIBUTION]

        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0-beta.1"),

        // --- [TESTING]

        .package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.1.1"),
        .package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"),
        .package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.2"),
        .package(url: "https://github.com/x-sheep/swift-property-based", from: "2.1.0"),
    ],
    targets: modules + applications + tests,
)

for target: Target in package.targets where target.type != .system {
    target.swiftSettings = swiftSettings + (target.resources == nil ? [softDeprecations] : []) + (target.swiftSettings ?? [])
    target.linkerSettings = linkerSettings + (target.linkerSettings ?? [])
    target.dependencies += target.type == .test ? [.product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")] : []
}
