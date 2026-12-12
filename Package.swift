// swift-tools-version: 6.4
import CompilerPluginSupport
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .strictMemorySafety(), .unsafeFlags(["-Xcc", "-std=c23"]),
    .unsafeFlags(["-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error),
    .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]
let softDeprecations: SwiftSetting = .unsafeFlags(["-warn-soft-deprecated"])
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

// --- [MODELS] --------------------------------------------------------------------------

let cTargets: [Target] = [
    .target(name: "DarwinC", path: "libs/swift/system/DarwinC", cSettings: [.unsafeFlags(["-std=c23"])], cxxSettings: [.unsafeFlags(["-std=c++26"])]),
    .target(
        name: "PrivateSPI", path: "libs/swift/macos/PrivateSPI", cSettings: [.unsafeFlags(["-std=c23"])], cxxSettings: [.unsafeFlags(["-std=c++26", "-fobjc-arc"])],
        linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("CoreServices"), .linkedFramework("IOKit"), .linkedFramework("QuartzCore"),
            .linkedFramework("CoreGraphics"),
            .unsafeFlags([
                "-Xlinker", "-F/System/Library/PrivateFrameworks", "-Xlinker", "-weak_framework", "-Xlinker", "SkyLight", "-Xlinker", "-weak_framework", "-Xlinker", "TCC", "-Xlinker",
                "-weak_framework", "-Xlinker", "MultitouchSupport", "-Xlinker", "-weak_framework", "-Xlinker", "WindowManagement"
            ])
        ]), .target(name: "ShaderLayout", path: "libs/swift/graphics/ShaderLayout", cSettings: [.unsafeFlags(["-std=c23"])])
]
let plugins: [Target] = [.plugin(name: "MetalShaderPlugin", capability: .buildTool(), path: "libs/swift/developer/MetalShaderPlugin")]
let macros: [Target] = [
    .macro(
        name: "SyntaxMacros",
        dependencies: [
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"), .product(name: "SwiftDiagnostics", package: "swift-syntax"), .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"), .product(name: "SwiftSyntaxMacros", package: "swift-syntax")
        ], path: "libs/swift/developer/SyntaxMacros")
]
let exportedModules: [Target] = [

    // --- [DATA]

    .target(name: "Search", dependencies: [.product(name: "Algorithms", package: "swift-algorithms")], path: "libs/swift/data/Search"),
    .target(name: "Errors", dependencies: ["Search", "SyntaxMacros", .product(name: "OrderedCollections", package: "swift-collections")], path: "libs/swift/data/Errors"),
    .target(name: "Encoding", dependencies: ["Errors", "SyntaxMacros"], path: "libs/swift/data/Encoding"),

    // --- [GRAPHICS]

    .target(
        name: "Color", dependencies: ["Errors", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "CasePaths", package: "swift-case-paths")], path: "libs/swift/graphics/Color"),
    .target(
        name: "Imaging",
        dependencies: ["Color", "Errors", "Host", "MetalPipeline", .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")],
        path: "libs/swift/graphics/Imaging"),
    .target(
        name: "MetalPipeline",
        dependencies: [
            "Errors", "ShaderLayout", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "DequeModule", package: "swift-collections"),
            .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/graphics/MetalPipeline", exclude: ["shaders.json", "Metal"], plugins: [.plugin(name: "MetalShaderPlugin")]),

    // --- [NETWORK]

    .target(
        name: "RPC",
        dependencies: [
            "Concurrency", "Encoding", "Errors", "Files", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tracing", package: "swift-distributed-tracing"),
            .product(name: "W3CTraceContext", package: "swift-w3c-trace-context")
        ], path: "libs/swift/network/RPC"),

    // --- [SYSTEM]

    .target(name: "Concurrency", dependencies: [.product(name: "DequeModule", package: "swift-collections")], path: "libs/swift/system/Concurrency"),

    // --- [OBSERVABILITY]

    .target(
        name: "Telemetry",
        dependencies: [
            "Encoding", "Errors", "Files", "Host", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Configuration", package: "swift-configuration"), .product(name: "CoreMetrics", package: "swift-metrics"),
            .product(name: "Instrumentation", package: "swift-distributed-tracing"), .product(name: "Logging", package: "swift-log"), .product(name: "OTel", package: "swift-otel"),
            .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Tracing", package: "swift-distributed-tracing")
        ], path: "libs/swift/observability/Telemetry"),

    // --- [MACOS]

    .target(
        name: "Trust",
        dependencies: ["DarwinC", "Encoding", "Errors", "Files", "Processes", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "CasePaths", package: "swift-case-paths")],
        path: "libs/swift/macos/Trust"),
    .target(name: "KeyLayout", dependencies: ["Encoding", "Errors", "Host", .product(name: "Algorithms", package: "swift-algorithms")], path: "libs/swift/macos/KeyLayout"),
    .target(
        name: "Desktop",
        dependencies: [
            "Concurrency", "Encoding", "Errors", "Host", "KeyLayout", "WindowLayout", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/Desktop"),
    .target(
        name: "Privacy",
        dependencies: [
            "Errors", "Host", "PrivateSPI", "Processes", "Trust", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths")
        ], path: "libs/swift/macos/Privacy"),
    .target(
        name: "AppleEvents",
        dependencies: [
            "Encoding", "Errors", "Files", "Processes", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/macos/AppleEvents"),
    .target(
        name: "WindowLayout",
        dependencies: [
            "Encoding", "Errors", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/WindowLayout"),
    .target(
        name: "WindowServer",
        dependencies: [
            "Concurrency", "Desktop", "Encoding", "Errors", "Files", "Imaging", "Privacy", "PrivateSPI", "Processes", "Trust", "WindowLayout",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"),
            .product(name: "DequeModule", package: "swift-collections"), .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/WindowServer", linkerSettings: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("IOSurface")]),
    .target(
        name: "WindowControl",
        dependencies: [
            "Appearance", "Applications", "Color", "Concurrency", "Desktop", "Effects", "Encoding", "Errors", "Files", "Interaction", "KeyLayout", "MetalPipeline", "Motion", "Privacy", "Processes",
            "RPC", "Search", "ShaderLayout", "Windowing", "WindowLayout", "WindowServer", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/WindowControl")
]
let internalModules: [Target] = [

    // --- [SYSTEM]

    .target(
        name: "Files",
        dependencies: [
            "Concurrency", "Errors", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths")
        ], path: "libs/swift/system/Files"),
    .target(
        name: "Processes", dependencies: ["Concurrency", "Errors", .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "Subprocess", package: "swift-subprocess")],
        path: "libs/swift/system/Processes", linkerSettings: [.linkedLibrary("bsm")]),
    .target(
        name: "Host",
        dependencies: [
            "DarwinC", "Errors", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/system/Host"),

    // --- [OBSERVABILITY]

    .target(
        name: "Diagnostics",
        dependencies: [
            "Concurrency", "Encoding", "Errors", "Files", "Processes", "Trust", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Subprocess", package: "swift-subprocess")
        ], path: "libs/swift/observability/Diagnostics"),

    // --- [MACOS]

    .target(
        name: "Applications",
        dependencies: [
            "AppleEvents", "Encoding", "Errors", "Files", "Processes", "Trust", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Configuration", package: "swift-configuration"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Sparkle", package: "Sparkle")
        ], path: "libs/swift/macos/Applications"),
    .target(
        name: "Automation",
        dependencies: [
            "AppleEvents", "Applications", "Concurrency", "DarwinExports", "Desktop", "Diagnostics", "Encoding", "Errors", "Files", "Host", "Imaging", "KeyLayout", "Privacy", "Processes", "RPC",
            "Telemetry", "Trust", "WindowLayout", "WindowServer", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"), .product(name: "DequeModule", package: "swift-collections"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tagged", package: "swift-tagged"), .product(name: "Tracing", package: "swift-distributed-tracing"),
            .product(name: "UnixSignals", package: "swift-service-lifecycle")
        ], path: "libs/swift/macos/Automation")
]
let sharedLibraries: [Target] = [
    .target(
        name: "DarwinExports",
        dependencies: [
            "Concurrency", "Encoding", "Errors", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/macos/DarwinExports", exclude: ["include"])
]
let userInterface: [Target] = [
    .target(
        name: "Appearance",
        dependencies: ["Color", "Concurrency", "Encoding", "Errors", "Files", "Motion", .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log")],
        path: "libs/swift/ui/Appearance", resources: [.process("Localizable.xcstrings")]),
    .target(
        name: "Canvas",
        dependencies: [
            "Appearance", "Color", "Effects", "Errors", "Imaging", "Interaction", "MetalPipeline", "Motion", "Windowing", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/ui/Canvas", resources: [.process("Localizable.xcstrings")]),
    .target(
        name: "Effects", dependencies: ["Appearance", "Errors", "MetalPipeline", "Motion", "ShaderLayout", .product(name: "Algorithms", package: "swift-algorithms")], path: "libs/swift/ui/Effects",
        exclude: ["shaders.json", "Metal"], plugins: ["MetalShaderPlugin"]),
    .target(
        name: "Interaction",
        dependencies: [
            "Appearance", "Color", "Concurrency", "Desktop", "Errors", "KeyLayout", "Motion", "Search", "Windowing", "WindowLayout", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/ui/Interaction"),
    .target(
        name: "Interface",
        dependencies: [
            "Appearance", "Color", "Errors", "Interaction", "KeyLayout", "Motion", "Overlays", "Search", "Windowing", "WindowLayout", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"), .product(name: "HeapModule", package: "swift-collections"),
            .product(name: "IdentifiedCollections", package: "swift-identified-collections"), .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/ui/Interface", resources: [.process("Localizable.xcstrings")]), .target(name: "Motion", dependencies: ["Errors"], path: "libs/swift/ui/Motion"),
    .target(
        name: "Overlays",
        dependencies: [
            "Appearance", "Concurrency", "Errors", "Interaction", "Motion", "Windowing", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"), .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
            .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/ui/Overlays", resources: [.process("Localizable.xcstrings")]),
    .target(
        name: "Windowing",
        dependencies: [
            "Concurrency", "Desktop", "Errors", "Host", "KeyLayout", "Motion", "WindowLayout", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/ui/Windowing", resources: [.process("Localizable.xcstrings")])
]
let applications: [Target] = [
    .target(name: "Atelier", dependencies: ["Applications", "Automation"], path: "products/apps/adobe/atelier", exclude: ["Atelier.xcodeproj", "Info.plist", "icons", "server"]),
    .target(
        name: "Relay",
        dependencies: [
            "Appearance", "Applications", "Concurrency", "Diagnostics", "Encoding", "Errors", "Files", "Interaction", "Interface", "Overlays", "Processes", "RPC", "Telemetry", "Windowing",
            .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Subprocess", package: "swift-subprocess"),
            .product(name: "Tracing", package: "swift-distributed-tracing")
        ], path: "products/macos/relay", exclude: ["AGENTS.md", "CLAUDE.md", "Helpers", "Relay.xcodeproj", "RelayMain.swift", "icons"], resources: [.process("Assets.xcassets")],
        swiftSettings: [.defaultIsolation(MainActor.self)]), .target(name: "Rasad", dependencies: ["Automation"], path: "products/macos/rasad", exclude: ["Rasad.xcodeproj", "icons", "server"])
]
let supportTargets: [Target] = [
    .target(
        name: "TestSupport", dependencies: ["Errors", .product(name: "Clocks", package: "swift-clocks"), .product(name: "IssueReporting", package: "swift-issue-reporting")],
        path: "tests/support/swift/TestSupport")
]
let unexportedSupportTargets: [Target] = [
    .target(name: "SnapshotTestSupport", dependencies: ["TestSupport", .product(name: "SnapshotTesting", package: "swift-snapshot-testing")], path: "tests/support/swift/SnapshotTestSupport")
]
let tests: [Target] = [
    .testTarget(
        name: "AppearanceTests",
        dependencies: [
            "Appearance", "Color", "Errors", "TestSupport", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "CustomDump", package: "swift-custom-dump")
        ], path: "tests/libs/swift/ui/Appearance"),
    .testTarget(
        name: "CanvasTests", dependencies: ["Appearance", "Canvas", "Color", "Motion", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/ui/Canvas"),
    .testTarget(name: "ColorTests", dependencies: ["Color", "Errors", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/graphics/Color"),
    .testTarget(name: "EffectsTests", dependencies: ["Appearance", "Effects", "Errors", "MetalPipeline", "Motion", "ShaderLayout", "TestSupport"], path: "tests/libs/swift/ui/Effects"),
    .testTarget(
        name: "InteractionTests",
        dependencies: [
            "Appearance", "Color", "Desktop", "Interaction", "KeyLayout", "Motion", "TestSupport", "WindowLayout", .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "tests/libs/swift/ui/Interaction"),
    .testTarget(
        name: "InterfaceTests",
        dependencies: [
            "Appearance", "Color", "Interaction", "Interface", "SnapshotTestSupport", "TestSupport", .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
            .product(name: "SnapshotTesting", package: "swift-snapshot-testing")
        ], path: "tests/libs/swift/ui/Interface"),
    .testTarget(name: "MotionTests", dependencies: ["Motion", "TestSupport", .product(name: "Clocks", package: "swift-clocks")], path: "tests/libs/swift/ui/Motion"),
    .testTarget(
        name: "OverlaysTests",
        dependencies: ["Motion", "Overlays", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "OrderedCollections", package: "swift-collections")],
        path: "tests/libs/swift/ui/Overlays"),
    .testTarget(
        name: "WindowingTests",
        dependencies: ["Errors", "Motion", "TestSupport", "Windowing", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "OrderedCollections", package: "swift-collections")],
        path: "tests/libs/swift/ui/Windowing"),
    .testTarget(
        name: "ErrorsTests", dependencies: ["Errors", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based")],
        path: "tests/libs/swift/data/Errors"),
    .testTarget(
        name: "EncodingTests",
        dependencies: [
            "Encoding", "Errors", "TestSupport", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based")
        ], path: "tests/libs/swift/data/Encoding"),
    .testTarget(name: "SearchTests", dependencies: ["Search", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/data/Search"),
    .testTarget(
        name: "ImagingTests",
        dependencies: ["Errors", "Host", "Imaging", "MetalPipeline", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/graphics/Imaging"),
    .testTarget(
        name: "MetalPipelineTests",
        dependencies: ["Errors", "MetalPipeline", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Tagged", package: "swift-tagged")],
        path: "tests/libs/swift/graphics/MetalPipeline"),
    .testTarget(
        name: "RPCTests",
        dependencies: [
            "Encoding", "Errors", "RPC", "TestSupport", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "CustomDump", package: "swift-custom-dump")
        ], path: "tests/libs/swift/network/RPC"),
    .testTarget(
        name: "ConcurrencyTests", dependencies: ["Concurrency", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/system/Concurrency"),
    .testTarget(
        name: "FilesTests", dependencies: ["Errors", "Files", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/system/Files"),
    .testTarget(
        name: "ProcessesTests",
        dependencies: [
            "Errors", "Processes", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "Subprocess", package: "swift-subprocess")
        ], path: "tests/libs/swift/system/Processes"),
    .testTarget(name: "DarwinCTests", dependencies: ["DarwinC", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/system/DarwinC"),
    .testTarget(name: "HostTests", dependencies: ["Errors", "Host", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/system/Host"),
    .testTarget(
        name: "WindowLayoutTests",
        dependencies: [
            "WindowLayout", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"),
            .product(name: "Tagged", package: "swift-tagged")
        ], path: "tests/libs/swift/macos/WindowLayout"),
    .testTarget(
        name: "DiagnosticsTests",
        dependencies: [
            "Diagnostics", "Encoding", "Errors", "Files", "Processes", "TestSupport", .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump")
        ], path: "tests/libs/swift/observability/Diagnostics"),
    .testTarget(
        name: "TelemetryTests",
        dependencies: [
            "Encoding", "Errors", "Files", "Telemetry", "TestSupport", .product(name: "Configuration", package: "swift-configuration"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "InMemoryLogging", package: "swift-log"), .product(name: "InMemoryTracing", package: "swift-distributed-tracing"),
            .product(name: "Instrumentation", package: "swift-distributed-tracing"), .product(name: "Logging", package: "swift-log"), .product(name: "OTel", package: "swift-otel"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Tracing", package: "swift-distributed-tracing")
        ], path: "tests/libs/swift/observability/Telemetry"),
    .testTarget(
        name: "TrustTests", dependencies: ["Encoding", "Errors", "Processes", "Trust", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/macos/Trust"),
    .testTarget(name: "KeyLayoutTests", dependencies: ["Errors", "KeyLayout", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/macos/KeyLayout"),
    .testTarget(
        name: "DesktopTests",
        dependencies: ["Desktop", "Errors", "KeyLayout", "WindowLayout", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Tagged", package: "swift-tagged")],
        path: "tests/libs/swift/macos/Desktop"),
    .testTarget(
        name: "WindowServerTests",
        dependencies: [
            "Desktop", "Encoding", "Errors", "Imaging", "PrivateSPI", "TestSupport", "Trust", "WindowLayout", "WindowServer", .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump")
        ], path: "tests/libs/swift/macos/WindowServer"),
    .testTarget(
        name: "ApplicationsTests", dependencies: ["Applications", "Errors", "TestSupport", .product(name: "InMemoryLogging", package: "swift-log"), .product(name: "Logging", package: "swift-log")],
        path: "tests/libs/swift/macos/Applications"),
    .testTarget(
        name: "AppleEventsTests",
        dependencies: [
            "AppleEvents", "Encoding", "Errors", "TestSupport", .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based")
        ], path: "tests/libs/swift/macos/AppleEvents"),
    .testTarget(
        name: "AutomationTests",
        dependencies: [
            "AppleEvents", "Applications", "Automation", "DarwinExports", "Desktop", "Diagnostics", "Encoding", "Errors", "Host", "KeyLayout", "Processes", "RPC", "TestSupport", "WindowLayout",
            "WindowServer", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "tests/libs/swift/macos/Automation"),
    .testTarget(name: "DarwinExportsTests", dependencies: ["DarwinExports", "Encoding", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/macos/DarwinExports"),
    .testTarget(
        name: "WindowControlTests",
        dependencies: [
            "Appearance", "Concurrency", "Desktop", "Effects", "Encoding", "Errors", "Interaction", "KeyLayout", "MetalPipeline", "Motion", "RPC", "ShaderLayout", "TestSupport", "WindowControl",
            "Windowing", "WindowLayout", "WindowServer", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "Tagged", package: "swift-tagged")
        ], path: "tests/libs/swift/macos/WindowControl"),
    .testTarget(
        name: "RelayTests",
        dependencies: [
            "Errors", "Relay", "SnapshotTestSupport", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "SnapshotTesting", package: "swift-snapshot-testing")
        ], path: "tests/products/macos/relay")
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "Rasm", defaultLocalization: "en", platforms: [.macOS(.v27)],
    products: (exportedModules + userInterface + applications + supportTargets).map { module in .library(name: module.name, targets: [module.name]) }
        + sharedLibraries.map { module in .library(name: module.name, type: .dynamic, targets: [module.name]) } + plugins.map { plugin in .plugin(name: plugin.name, targets: [plugin.name]) },
    dependencies: [

        // --- [LANGUAGE]

        .package(url: "https://github.com/apple/swift-algorithms", from: "1.2.1"), .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.7"),
        .package(url: "https://github.com/pointfreeco/swift-case-paths", from: "1.10.0"), .package(url: "https://github.com/apple/swift-collections", from: "1.7.7"),
        .package(url: "https://github.com/pointfreeco/swift-concurrency-extras", from: "1.4.3"), .package(url: "https://github.com/pointfreeco/swift-identified-collections", from: "1.1.1"),
        .package(url: "https://github.com/swiftlang/swift-syntax", from: "604.0.0"), .package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0"),

        // --- [SYSTEM]

        .package(url: "https://github.com/apple/swift-configuration", from: "1.6.0", traits: [.defaults, "PropertyList", "Reloading", "Logging"]),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.13.0"), .package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.3"),

        // --- [OBSERVABILITY]

        .package(url: "https://github.com/apple/swift-distributed-tracing", from: "1.8.0"), .package(url: "https://github.com/apple/swift-log", from: "1.18.0"),
        .package(url: "https://github.com/apple/swift-metrics", from: "2.13.1"), .package(url: "https://github.com/swift-otel/swift-otel", from: "1.6.1", traits: ["OTLPHTTP"]),
        .package(url: "https://github.com/swift-otel/swift-otel-semantic-conventions", .upToNextMinor(from: "1.44.0"), traits: [.defaults, "Experimental"]),
        .package(url: "https://github.com/swift-otel/swift-w3c-trace-context", from: "1.0.0"),

        // --- [DISTRIBUTION]

        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0-beta.2"),

        // --- [TESTING]

        .package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.1.1"), .package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"),
        .package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.2"), .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.19.7"),
        .package(url: "https://github.com/x-sheep/swift-property-based", from: "2.1.0")
    ], targets: cTargets + macros + plugins + exportedModules + internalModules + sharedLibraries + userInterface + applications + supportTargets + unexportedSupportTargets + tests)

let cTargetNames = Set(cTargets.map(\.name))

for target: Target in package.targets where target.type != .system && target.type != .plugin {
    if !cTargetNames.contains(target.name) {
        target.swiftSettings = swiftSettings + (target.resources == nil && (target.plugins?.isEmpty ?? true) ? [softDeprecations] : []) + (target.swiftSettings ?? [])
        target.dependencies += target.type == .test ? [.product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")] : []
    }
    target.linkerSettings = linkerSettings + (target.linkerSettings ?? [])
}
