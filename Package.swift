// swift-tools-version: 6.4
import CompilerPluginSupport
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let cLanguageStandard = CLanguageStandard.c2x
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .strictMemorySafety(),
    .unsafeFlags(["-Xcc", "-std=\(cLanguageStandard.rawValue)", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]
let checkedSettings = swiftSettings + [.unsafeFlags(["-warn-soft-deprecated"])]
let linkChecks: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

// --- [MODELS] --------------------------------------------------------------------------

let nativeLibraries: [Target] = [
    .systemLibrary(name: "DarwinC", path: "libs/swift/system/DarwinC/include"), .systemLibrary(name: "DarwinExportsABI", path: "libs/swift/macos/DarwinExports/include"),
    .target(
        name: "ImagingLayout", dependencies: ["ShadingLayout"], path: "libs/cpp/graphics/imaging", exclude: ["analysis", "color", "finish", "optics", "present", "procedural"], publicHeadersPath: "."),
    .systemLibrary(name: "ShadingLayout", path: "libs/cpp/graphics/shading"), .systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector")
]
let privateSPI = Target.target(
    name: "PrivateSPI", path: "libs/swift/macos/PrivateSPI", cxxSettings: [.unsafeFlags(["-std=c++26"])],
    linkerSettings: [
        .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("CoreServices"), .linkedFramework("IOKit"), .linkedFramework("QuartzCore"),
        .linkedFramework("CoreGraphics"),
        .unsafeFlags([
            "-Xlinker", "-F/System/Library/PrivateFrameworks", "-Xlinker", "-weak_framework", "-Xlinker", "SkyLight", "-Xlinker", "-weak_framework", "-Xlinker", "TCC", "-Xlinker", "-weak_framework",
            "-Xlinker", "MultitouchSupport", "-Xlinker", "-weak_framework", "-Xlinker", "WindowManagement"
        ])
    ])
let metalCompiler = Target.executableTarget(
    name: "MetalCompiler", dependencies: ["Concurrency", .product(name: "Subprocess", package: "swift-subprocess")], path: "libs/swift/developer/MetalShaderPlugin/Driver",
    swiftSettings: checkedSettings, linkerSettings: linkChecks)
let plugins: [Target] = [
    .plugin(name: "MetalShaderPlugin", capability: .buildTool(), dependencies: [.target(name: metalCompiler.name)], path: "libs/swift/developer/MetalShaderPlugin", exclude: ["Driver"])
]
let macros: [Target] = [
    .macro(
        name: "CodingMacros",
        dependencies: [
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"), .product(name: "SwiftDiagnostics", package: "swift-syntax"), .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"), .product(name: "SwiftIfConfig", package: "swift-syntax"), .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax")
        ], path: "libs/swift/developer/CodingMacros", swiftSettings: checkedSettings, linkerSettings: linkChecks)
]
let libraries: [Target] = [
    .target(name: "ShaderLayout", path: "libs/swift/graphics/ShaderLayout", cSettings: [.headerSearchPath("../../../cpp")]),
    .target(name: "Pointer", dependencies: [], path: "libs/swift/hid/Pointer", swiftSettings: checkedSettings),
    .target(
        name: "Keyboard", dependencies: ["Caching", "Encoding", "Host", .product(name: "Algorithms", package: "swift-algorithms")], path: "libs/swift/hid/Keyboard", swiftSettings: checkedSettings),
    .target(name: "Caching", dependencies: [.product(name: "OrderedCollections", package: "swift-collections")], path: "libs/swift/storage/Caching", swiftSettings: checkedSettings),
    .target(
        name: "Search", dependencies: ["Encoding", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "HeapModule", package: "swift-collections")],
        path: "libs/swift/text/Search", swiftSettings: checkedSettings),
    .target(name: "Encoding", dependencies: ["CodingMacros"], path: "libs/swift/serialization/Encoding", swiftSettings: checkedSettings),
    .target(
        name: "Color", dependencies: ["Encoding", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "CasePaths", package: "swift-case-paths")],
        path: "libs/swift/graphics/Color", swiftSettings: checkedSettings),
    .target(
        name: "Rendering",
        dependencies: [
            "Caching", "Color", "Concurrency", "Encoding", "Host", "ImagingLayout", "ShaderLayout", "ShadingLayout", "VectorLayout", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "DequeModule", package: "swift-collections"), .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/graphics/Rendering", exclude: ["Metal"], swiftSettings: swiftSettings, plugins: ["MetalShaderPlugin"]),
    .target(name: "Concurrency", dependencies: [.product(name: "DequeModule", package: "swift-collections")], path: "libs/swift/system/Concurrency", swiftSettings: checkedSettings),
    .target(
        name: "Files",
        dependencies: [
            "Concurrency", "Encoding", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths")
        ], path: "libs/swift/system/Files", swiftSettings: checkedSettings),
    .target(
        name: "Processes",
        dependencies: ["Concurrency", "DarwinC", "Encoding", "Files", .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "Subprocess", package: "swift-subprocess")],
        path: "libs/swift/system/Processes", swiftSettings: checkedSettings, linkerSettings: [.linkedLibrary("bsm")]),
    .target(
        name: "Host",
        dependencies: [
            "Concurrency", "DarwinC", "Encoding", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/system/Host", swiftSettings: checkedSettings),
    .target(
        name: "RPC",
        dependencies: [
            "Concurrency", "Encoding", "Files", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tracing", package: "swift-distributed-tracing"),
            .product(name: "W3CTraceContext", package: "swift-w3c-trace-context")
        ], path: "libs/swift/network/RPC", swiftSettings: checkedSettings),
    .target(
        name: "Applications",
        dependencies: [
            "Caching", "DarwinC", "Encoding", "Files", "Processes", "Search", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/macos/Applications", swiftSettings: checkedSettings),
    .target(
        name: "Hosting",
        dependencies: [
            "Applications", "Caching", "Concurrency", "Encoding", "Files", "Host", "Processes", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Configuration", package: "swift-configuration"), .product(name: "CoreMetrics", package: "swift-metrics"),
            .product(name: "Instrumentation", package: "swift-distributed-tracing"), .product(name: "Logging", package: "swift-log"), .product(name: "OTel", package: "swift-otel"),
            .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Sparkle", package: "Sparkle"), .product(name: "Subprocess", package: "swift-subprocess"),
            .product(name: "Tracing", package: "swift-distributed-tracing"), .product(name: "UnixSignals", package: "swift-service-lifecycle")
        ], path: "libs/swift/macos/Hosting", swiftSettings: checkedSettings),
    .target(
        name: "Desktop",
        dependencies: [
            "Concurrency", "Encoding", "Host", "Keyboard", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/Desktop", swiftSettings: checkedSettings),
    .target(
        name: "WindowServer",
        dependencies: [
            "Applications", "Concurrency", "Desktop", "Encoding", "Files", "Host", "PrivateSPI", "Processes", "Rendering", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "IdentifiedCollections", package: "swift-identified-collections"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/WindowServer", swiftSettings: checkedSettings, linkerSettings: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("IOSurface")]),
    .target(
        name: "Automation",
        dependencies: [
            "Applications", "Concurrency", "DarwinExports", "Desktop", "Encoding", "Files", "Host", "Hosting", "Keyboard", "Pointer", "Processes", "RPC", "Rendering", "Search", "WindowServer",
            .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/Automation", swiftSettings: checkedSettings),
    .target(
        name: "WindowControl",
        dependencies: [
            "Applications", "Color", "Concurrency", "Desktop", "Effects", "Encoding", "Files", "Interface", "Keyboard", "Pointer", "Processes", "RPC", "Rendering", "Search", "ShaderLayout",
            "WindowServer", .product(name: "Algorithms", package: "swift-algorithms"), .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "IdentifiedCollections", package: "swift-identified-collections"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/macos/WindowControl", swiftSettings: checkedSettings),
    .target(
        name: "Interface",
        dependencies: [
            "Caching", "Color", "Concurrency", "DarwinC", "Desktop", "Encoding", "Files", "Host", "Keyboard", "Pointer", "Search", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"),
            .product(name: "IdentifiedCollections", package: "swift-identified-collections"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Tagged", package: "swift-tagged")
        ], path: "libs/swift/ui/Interface", resources: [.process("Localizable.xcstrings")], swiftSettings: swiftSettings),
    .target(
        name: "Effects",
        dependencies: [
            "Encoding", "Interface", "Rendering", "ShaderLayout", "ShadingLayout", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras")
        ], path: "libs/swift/ui/Effects", exclude: ["Metal"], swiftSettings: swiftSettings, plugins: ["MetalShaderPlugin"]),
    .target(
        name: "Canvas",
        dependencies: [
            "Color", "Desktop", "Effects", "Encoding", "Interface", "Pointer", "Rendering", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "OrderedCollections", package: "swift-collections")
        ], path: "libs/swift/ui/Canvas", resources: [.process("Localizable.xcstrings")], swiftSettings: swiftSettings)
]
let sharedLibraries: [Target] = [
    .target(
        name: "DarwinExports",
        dependencies: ["Concurrency", "DarwinExportsABI", "Encoding", .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "OrderedCollections", package: "swift-collections")],
        path: "libs/swift/macos/DarwinExports", exclude: ["include"], swiftSettings: checkedSettings, linkerSettings: linkChecks)
]
let applications: [Target] = [
    .target(
        name: "Relay",
        dependencies: [
            "Applications", "Concurrency", "Encoding", "Files", "Hosting", "Interface", "Processes", "RPC", .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tracing", package: "swift-distributed-tracing")
        ], path: "products/macos/relay", exclude: ["AGENTS.md", "CLAUDE.md", "Helpers", "Relay.xcodeproj", "RelayMain.swift", "icons"], resources: [.process("Assets.xcassets")],
        swiftSettings: swiftSettings + [.defaultIsolation(MainActor.self)]),
    .target(name: "Rasad", dependencies: ["Automation"], path: "products/macos/rasad", exclude: ["Rasad.xcodeproj", "icons", "server"], swiftSettings: checkedSettings),
    .target(
        name: "Atelier", dependencies: ["Applications", "Automation"], path: "products/apps/adobe/atelier", exclude: ["Atelier.xcodeproj", "Info.plist", "icons", "server"],
        swiftSettings: checkedSettings)
]
let supportTargets: [Target] = [.target(name: "TestSupport", dependencies: ["Encoding"], path: "tests/support/swift/TestSupport", swiftSettings: checkedSettings)]
let unexportedSupportTargets: [Target] = [
    .target(
        name: "SnapshotTestSupport", dependencies: ["TestSupport", .product(name: "SnapshotTesting", package: "swift-snapshot-testing")], path: "tests/support/swift/SnapshotTestSupport",
        swiftSettings: checkedSettings)
]
let tests: [Target] = [
    .testTarget(
        name: "KeyboardTests",
        dependencies: [
            "Encoding", "Keyboard", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/hid/Keyboard", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "SearchTests", dependencies: ["Search", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")],
        path: "tests/libs/swift/text/Search", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "EncodingTests",
        dependencies: [
            "Encoding", "Processes", "Search", "TestSupport", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/serialization/Encoding", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "ColorTests",
        dependencies: ["Color", "Encoding", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")],
        path: "tests/libs/swift/graphics/Color", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "RenderingTests",
        dependencies: [
            "Encoding", "Rendering", "ShaderLayout", "ShadingLayout", "TestSupport", "VectorLayout", .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Tagged", package: "swift-tagged"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/graphics/Rendering", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "ConcurrencyTests",
        dependencies: [
            "Concurrency", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/system/Concurrency", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "FilesTests",
        dependencies: [
            "Encoding", "Files", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/system/Files", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "ProcessesTests",
        dependencies: [
            "Encoding", "Processes", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/system/Processes", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "HostTests",
        dependencies: [
            "DarwinC", "Encoding", "Host", "Processes", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/system/Host", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "RPCTests",
        dependencies: [
            "Encoding", "RPC", "Search", "TestSupport", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/network/RPC", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "ApplicationsTests",
        dependencies: [
            "Applications", "Encoding", "Processes", "Search", "TestSupport", .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/macos/Applications", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "HostingTests",
        dependencies: [
            "Applications", "Encoding", "Files", "Hosting", "Processes", "TestSupport", .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "Configuration", package: "swift-configuration"), .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "InMemoryLogging", package: "swift-log"),
            .product(name: "InMemoryTracing", package: "swift-distributed-tracing"), .product(name: "Instrumentation", package: "swift-distributed-tracing"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OTel", package: "swift-otel"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Tracing", package: "swift-distributed-tracing"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/macos/Hosting", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "DesktopTests",
        dependencies: [
            "Desktop", "Encoding", "Interface", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"),
            .product(name: "Tagged", package: "swift-tagged"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/macos/Desktop", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "AutomationTests",
        dependencies: [
            "Applications", "Automation", "Desktop", "Encoding", "Host", "Hosting", "Keyboard", "Processes", "RPC", "Search", "TestSupport", "WindowServer",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"), .product(name: "Subprocess", package: "swift-subprocess"),
            .product(name: "Tagged", package: "swift-tagged"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/macos/Automation", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "WindowControlTests",
        dependencies: [
            "Concurrency", "Desktop", "Effects", "Encoding", "Interface", "Keyboard", "RPC", "Rendering", "ShaderLayout", "TestSupport", "WindowControl", "WindowServer",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "Tagged", package: "swift-tagged"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/macos/WindowControl", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "WindowServerTests",
        dependencies: [
            "Desktop", "Encoding", "Rendering", "TestSupport", "WindowServer", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "Tagged", package: "swift-tagged"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/macos/WindowServer", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "DarwinExportsTests",
        dependencies: ["DarwinExports", "DarwinExportsABI", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")],
        path: "tests/libs/swift/macos/DarwinExports", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "InterfaceTests",
        dependencies: [
            "Caching", "Color", "Desktop", "Encoding", "Interface", "Keyboard", "Pointer", "Search", "SnapshotTestSupport", "TestSupport",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"), .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "IdentifiedCollections", package: "swift-identified-collections"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "SnapshotTesting", package: "swift-snapshot-testing"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/libs/swift/ui/Interface", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "EffectsTests",
        dependencies: ["Effects", "Encoding", "Interface", "Rendering", "ShaderLayout", "TestSupport", .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")],
        path: "tests/libs/swift/ui/Effects", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "CanvasTests",
        dependencies: ["Canvas", "Pointer", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")],
        path: "tests/libs/swift/ui/Canvas", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "DarwinCTests",
        dependencies: ["DarwinC", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")],
        path: "tests/libs/swift/system/DarwinC", swiftSettings: checkedSettings, linkerSettings: linkChecks),
    .testTarget(
        name: "RelayTests",
        dependencies: [
            "Encoding", "Interface", "Relay", "SnapshotTestSupport", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "IdentifiedCollections", package: "swift-identified-collections"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "SnapshotTesting", package: "swift-snapshot-testing"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
        ], path: "tests/products/macos/relay", swiftSettings: checkedSettings, linkerSettings: linkChecks)
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "Rasm", defaultLocalization: "en", platforms: [.macOS(.v27)],
    products: (nativeLibraries + libraries + applications + supportTargets).map { module in .library(name: module.name, targets: [module.name]) }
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
    ], targets: nativeLibraries + macros + [privateSPI, metalCompiler] + plugins + libraries + sharedLibraries + applications + supportTargets + unexportedSupportTargets + tests,
    cLanguageStandard: cLanguageStandard)
