// swift-tools-version: 6.4
import CompilerPluginSupport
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
    .unsafeFlags(["-Xcc", "-std=c23"]),
    .unsafeFlags(["-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "200"]),
    .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error),
    .treatWarning("NoUseUnstructuredThrowingTask", as: .error),
    .treatWarning("StrictLanguageFeatures", as: .error),
]
let softDeprecations: SwiftSetting = .unsafeFlags(["-warn-soft-deprecated"])
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]
let privateFrameworks: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-F/System/Library/PrivateFrameworks"])]

// --- [MODELS] --------------------------------------------------------------------------

let cTargets: [Target] = [
    .target(
        name: "DarwinExportsABI",
        path: "libs/swift/macos/DarwinExportsABI",
        publicHeadersPath: "include",
        cSettings: [.unsafeFlags(["-std=c23"])],
    ),
    .target(
        name: "DarwinMacros",
        path: "libs/swift/system/DarwinMacros",
        publicHeadersPath: "include",
        cSettings: [.unsafeFlags(["-std=c23"])],
    ),
    .target(
        name: "PrivateSPI",
        path: "libs/swift/macos/PrivateSPI",
        publicHeadersPath: "include",
        cSettings: [.unsafeFlags(["-std=c23"])],
        cxxSettings: [.unsafeFlags(["-std=c++26", "-fobjc-arc"])],
        linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("CoreServices"),
            .linkedFramework("IOKit"), .linkedFramework("QuartzCore"), .linkedFramework("CoreGraphics"),
            .unsafeFlags([
                "-Xlinker", "-F/System/Library/PrivateFrameworks", "-Xlinker", "-weak_framework", "-Xlinker", "SkyLight",
                "-Xlinker", "-weak_framework", "-Xlinker", "TCC", "-Xlinker", "-weak_framework", "-Xlinker", "MultitouchSupport",
                "-Xlinker", "-weak_framework", "-Xlinker", "WindowManagement",
            ]),
        ],
    ),
    .target(
        name: "ShaderABI",
        path: "libs/swift/graphics/ShaderABI",
        publicHeadersPath: "include",
        cSettings: [.unsafeFlags(["-std=c23"])],
    ),
    .target(
        name: "SystemSPI",
        path: "libs/swift/macos/SystemSPI",
        publicHeadersPath: "include",
        cSettings: [.unsafeFlags(["-std=c23"])],
        cxxSettings: [.unsafeFlags(["-std=c++26", "-fobjc-arc"])],
    ),
]
let plugins: [Target] = [
    .plugin(
        name: "MetalShaderPlugin",
        capability: .buildTool(),
        path: "libs/swift/graphics/MetalShaderPlugin",
    )
]
let macros: [Target] = [
    .target(
        name: "MacroSupport",
        dependencies: [
            .product(name: "SwiftDiagnostics", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        ],
        path: "libs/swift/data/MacroSupport",
    ),
    .macro(
        name: "ErrorsMacros",
        dependencies: [
            "MacroSupport",
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            .product(name: "SwiftDiagnostics", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        ],
        path: "libs/swift/data/ErrorsMacros",
    ),
    .macro(
        name: "CodingMacros",
        dependencies: [
            "MacroSupport",
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            .product(name: "SwiftDiagnostics", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        ],
        path: "libs/swift/data/CodingMacros",
    ),
]
let modules: [Target] = [

    // --- [DATA]

    .target(name: "Search", dependencies: [.product(name: "HeapModule", package: "swift-collections")], path: "libs/swift/data/Search"),
    .target(name: "Errors", dependencies: ["ErrorsMacros", "Search"], path: "libs/swift/data/Errors"),
    .target(name: "Encoding", dependencies: ["CodingMacros", "Errors"], path: "libs/swift/data/Encoding"),

    // --- [GRAPHICS]

    .target(
        name: "Imaging",
        dependencies: [
            "Errors",
            "Host",
            "MetalPipeline",
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/graphics/Imaging",
    ),
    .target(
        name: "MetalPipeline",
        dependencies: ["Errors", "ShaderABI"],
        path: "libs/swift/graphics/MetalPipeline",
        exclude: ["shaders.json"],
        plugins: [.plugin(name: "MetalShaderPlugin")],
    ),

    // --- [NETWORK]

    .target(
        name: "RPC",
        dependencies: [
            "Concurrency", "Encoding", "Errors", "Processes",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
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
            "Concurrency", "Errors", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
        ],
        path: "libs/swift/system/Files",
    ),
    .target(
        name: "Processes",
        dependencies: [
            "Concurrency", "Errors", .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/system/Processes",
        linkerSettings: [.linkedLibrary("bsm")],
    ),
    .target(
        name: "Host",
        dependencies: [
            "DarwinMacros", "Errors", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"),
        ],
        path: "libs/swift/system/Host",
    ),
    .target(name: "WindowLayout", dependencies: ["Encoding", "Search"], path: "libs/swift/system/WindowLayout"),

    // --- [OBSERVABILITY]

    .target(
        name: "Diagnostics",
        dependencies: [
            "Concurrency", "Encoding", "Errors", "Files", "Processes", "Trust", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/observability/Diagnostics",
    ),
    .target(
        name: "Telemetry",
        dependencies: [
            "Encoding", "Errors", "Files", "Host", "Processes", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Configuration", package: "swift-configuration"),
            .product(name: "CoreMetrics", package: "swift-metrics"), .product(name: "Instrumentation", package: "swift-distributed-tracing"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "OTel", package: "swift-otel"), .product(name: "OTelSemanticConventions", package: "swift-otel-semantic-conventions"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Tracing", package: "swift-distributed-tracing"),
        ],
        path: "libs/swift/observability/Telemetry",
    ),

    // --- [MACOS]

    .target(
        name: "Trust",
        dependencies: ["Encoding", "Errors", "Files", "Processes", "SystemSPI", .product(name: "CasePaths", package: "swift-case-paths")],
        path: "libs/swift/macos/Trust",
    ),
    .target(name: "KeyLayout", dependencies: ["Encoding", "Errors"], path: "libs/swift/macos/KeyLayout"),
    .target(
        name: "Desktop",
        dependencies: ["Encoding", "Errors", "KeyLayout", "WindowLayout", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms")],
        path: "libs/swift/macos/Desktop",
    ),
    .target(
        name: "Privacy",
        dependencies: [
            "Errors", "Host", "PrivateSPI", "Processes", "Trust",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
        ],
        path: "libs/swift/macos/Privacy",
        linkerSettings: privateFrameworks,
    ),
    .target(
        name: "WindowServer",
        dependencies: [
            "Concurrency", "Desktop", "Encoding", "Errors", "Imaging", "Privacy", "PrivateSPI", "Trust", "WindowLayout",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"),
        ],
        path: "libs/swift/macos/WindowServer",
        linkerSettings: privateFrameworks + [.linkedFramework("ScreenCaptureKit"), .linkedFramework("IOSurface")],
    ),
    .target(
        name: "DesktopInput",
        dependencies: [
            "Concurrency", "Desktop", "Encoding", "Errors", "KeyLayout", "Privacy", "PrivateSPI", "Trust", "WindowServer",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"),
        ],
        path: "libs/swift/macos/DesktopInput",
        linkerSettings: privateFrameworks,
    ),
    .target(
        name: "Applications",
        dependencies: [
            "Encoding", "Errors", "Files", "Processes", "Trust",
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
            "Applications", "Encoding", "Errors", "Files", "Trust",
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "Configuration", package: "swift-configuration"),
            .product(name: "Logging", package: "swift-log"),
        ],
        path: "libs/swift/macos/Launchd",
    ),
    .target(
        name: "AppleEvents",
        dependencies: [
            "Encoding", "Errors", "Files", "Processes",
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/macos/AppleEvents",
    ),
    .target(
        name: "Automation",
        dependencies: [
            "AppleEvents", "Applications", "Concurrency", "DarwinExports", "Desktop", "Diagnostics", "Encoding", "Errors", "Files", "Host", "Imaging",
            "KeyLayout", "Privacy", "PrivateSPI", "Processes", "Trust", "WindowLayout", "WindowServer",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "libs/swift/macos/Automation",
        linkerSettings: privateFrameworks,
    ),
    .target(
        name: "AutomationServer",
        dependencies: [
            "AppleEvents", "Applications", "Automation", "Concurrency", "Desktop", "Diagnostics", "Encoding", "Errors", "Host", "Launchd", "Privacy", "Processes",
            "RPC", "Telemetry", "Trust",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "Tracing", package: "swift-distributed-tracing"),
            .product(name: "UnixSignals", package: "swift-service-lifecycle"),
        ],
        path: "libs/swift/macos/AutomationServer",
    ),
    .target(
        name: "WindowControl",
        dependencies: [
            "Applications", "Concurrency", "Desktop", "DesktopInput", "Encoding", "Errors", "Files", "KeyLayout", "Privacy", "Processes", "RPC",
            "WindowHUD", "Windowing", "WindowLayout", "WindowServer",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
        ],
        path: "libs/swift/macos/WindowControl",
    ),
]
let sharedLibraries: [Target] = [
    .target(
        name: "DarwinExports",
        dependencies: [
            "CodingMacros", "Encoding", "Errors", "ErrorsMacros",
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/macos/DarwinExports",
    )
]
let userInterface: [Target] = [
    .target(
        name: "Appearance",
        dependencies: [
            "Encoding", "Errors", "Files", "Motion",
            .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Logging", package: "swift-log"),
        ],
        path: "libs/swift/ui/Appearance",
        resources: [.process("Localizable.xcstrings")],
    ),
    .target(
        name: "Effects",
        dependencies: ["Appearance", "MetalPipeline", "Motion", "ShaderABI"],
        path: "libs/swift/ui/Effects",
        exclude: ["shaders.json"],
        plugins: ["MetalShaderPlugin"],
    ),
    .target(
        name: "Graphics",
        dependencies: [
            "Appearance",
            "Effects",
            "Imaging",
            "Interaction",
            "MetalPipeline",
            "Motion",
            "Pointer",
            "Windowing",
            .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/ui/Graphics",
        resources: [.process("Localizable.xcstrings")],
    ),
    .target(
        name: "Interaction",
        dependencies: [
            "Appearance",
            "KeyLayout",
            "Motion",
            "Pointer",
            "Search",
            "Windowing",
            .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/ui/Interaction",
    ),
    .target(
        name: "Interface",
        dependencies: [
            "Appearance",
            "Effects",
            "Encoding",
            "Graphics",
            "Interaction",
            "KeyLayout",
            "Motion",
            "Overlays",
            "Pointer",
            "Search",
            "Windowing",
            "WindowLayout",
            .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "HeapModule", package: "swift-collections"),
            .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "SwiftUINavigation", package: "swift-navigation"),
        ],
        path: "libs/swift/ui/Interface",
        resources: [.process("Localizable.xcstrings")],
    ),
    .target(name: "Motion", path: "libs/swift/ui/Motion"),
    .target(
        name: "Overlays",
        dependencies: [
            "Appearance",
            "Concurrency",
            "Interaction",
            "Motion",
            "Pointer",
            "Windowing",
            .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "HeapModule", package: "swift-collections"),
            .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "SwiftUINavigation", package: "swift-navigation"),
        ],
        path: "libs/swift/ui/Overlays",
        resources: [.process("Localizable.xcstrings")],
    ),
    .target(
        name: "Pointer",
        dependencies: ["Appearance", "Desktop", "KeyLayout", "Motion"],
        path: "libs/swift/ui/Pointer",
    ),
    .target(
        name: "WindowHUD",
        dependencies: [
            "Appearance",
            "Effects",
            "MetalPipeline",
            "Motion",
            "Pointer",
            "PrivateSPI",
            "ShaderABI",
            "Windowing",
            "WindowLayout",
            "WindowServer",
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/ui/WindowHUD",
        linkerSettings: privateFrameworks,
    ),
    .target(
        name: "Windowing",
        dependencies: [
            "Appearance",
            "Desktop",
            "Host",
            "KeyLayout",
            "Motion",
            "Pointer",
            "WindowLayout",
            .product(name: "Algorithms", package: "swift-algorithms"),
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "libs/swift/ui/Windowing",
        resources: [.process("Localizable.xcstrings")],
    ),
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
            "Applications", "Concurrency", "Diagnostics", "Encoding", "Errors", "Files", "Interaction", "Interface", "Motion", "Overlays", "Processes", "RPC",
            "Telemetry", "Windowing",
            .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"), .product(name: "CasePaths", package: "swift-case-paths"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Logging", package: "swift-log"),
            .product(name: "OrderedCollections", package: "swift-collections"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "Subprocess", package: "swift-subprocess"), .product(name: "Tracing", package: "swift-distributed-tracing"),
        ],
        path: "products/macos/relay",
        exclude: ["AGENTS.md", "CLAUDE.md", "Helpers", "Relay.xcodeproj", "RelayMain.swift", "icons"],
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
let supportTargets: [Target] = [
    .target(
        name: "TestSupport",
        dependencies: [.product(name: "Clocks", package: "swift-clocks"), .product(name: "IssueReporting", package: "swift-issue-reporting")],
        path: "tests/support/swift",
    )
]
let unexportedSupportTargets: [Target] = [
    .target(
        name: "SnapshotTestSupport",
        dependencies: ["TestSupport", .product(name: "SnapshotTesting", package: "swift-snapshot-testing")],
        path: "tests/support/swift-snapshots",
    )
]
let tests: [Target] = [
    .testTarget(
        name: "AppearanceTests",
        dependencies: ["Appearance", "Errors", "TestSupport", .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/ui/Appearance",
    ),
    .testTarget(
        name: "EffectsTests",
        dependencies: ["Appearance", "Effects", "MetalPipeline", "Motion", "ShaderABI", "TestSupport"],
        path: "tests/libs/swift/ui/Effects",
    ),
    .testTarget(
        name: "GraphicsTests",
        dependencies: [
            "Graphics",
            "TestSupport",
            .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/ui/Graphics",
    ),
    .testTarget(
        name: "InteractionTests",
        dependencies: [
            "Appearance",
            "Interaction",
            "KeyLayout",
            "Motion",
            .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "tests/libs/swift/ui/Interaction",
    ),
    .testTarget(
        name: "InterfaceTests",
        dependencies: [
            "Appearance",
            "Interaction",
            "Interface",
            "SnapshotTestSupport",
            "TestSupport",
            .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
        ],
        path: "tests/libs/swift/ui/Interface",
    ),
    .testTarget(
        name: "MotionTests",
        dependencies: ["Motion", "TestSupport", .product(name: "Clocks", package: "swift-clocks")],
        path: "tests/libs/swift/ui/Motion",
    ),
    .testTarget(
        name: "OverlaysTests",
        dependencies: [
            "Motion",
            "Overlays",
            "TestSupport",
            .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "tests/libs/swift/ui/Overlays",
    ),
    .testTarget(
        name: "PointerTests",
        dependencies: ["KeyLayout", "Motion", "Pointer", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/ui/Pointer",
    ),
    .testTarget(
        name: "WindowHUDTests",
        dependencies: [
            "Appearance",
            "Effects",
            "MetalPipeline",
            "Motion",
            "ShaderABI",
            "TestSupport",
            "WindowHUD",
            "Windowing",
            "WindowLayout",
            "WindowServer",
            .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/ui/WindowHUD",
        linkerSettings: privateFrameworks,
    ),
    .testTarget(
        name: "WindowingTests",
        dependencies: [
            "Appearance",
            "Motion",
            "Windowing",
            .product(name: "OrderedCollections", package: "swift-collections"),
        ],
        path: "tests/libs/swift/ui/Windowing",
    ),
    .testTarget(
        name: "ErrorsTests",
        dependencies: [
            "Errors", .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based"),
        ],
        path: "tests/libs/swift/data/Errors",
    ),
    .testTarget(
        name: "EncodingTests",
        dependencies: [
            "Encoding", "Errors", "MacroSupport", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"),
            .product(name: "SwiftDiagnostics", package: "swift-syntax"), .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
        ],
        path: "tests/libs/swift/data/Encoding",
    ),
    .testTarget(
        name: "SearchTests",
        dependencies: ["Search", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/data/Search",
    ),
    .testTarget(
        name: "ImagingTests",
        dependencies: [
            "Host", "Imaging", "MetalPipeline", "TestSupport",
            .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/graphics/Imaging",
    ),
    .testTarget(
        name: "MetalPipelineTests",
        dependencies: ["MetalPipeline", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/graphics/MetalPipeline",
    ),
    .testTarget(
        name: "RPCTests",
        dependencies: [
            "Encoding", "Errors", "RPC", .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/network/RPC",
    ),
    .testTarget(
        name: "ConcurrencyTests",
        dependencies: ["Concurrency", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/system/Concurrency",
    ),
    .testTarget(
        name: "FilesTests",
        dependencies: ["Errors", "Files", "TestSupport", .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/system/Files",
    ),
    .testTarget(
        name: "ProcessesTests",
        dependencies: [
            "Errors", "Processes", "TestSupport", .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "tests/libs/swift/system/Processes",
    ),
    .testTarget(name: "HostTests", dependencies: ["Errors", "Host", .product(name: "CustomDump", package: "swift-custom-dump")], path: "tests/libs/swift/system/Host"),
    .testTarget(
        name: "WindowLayoutTests",
        dependencies: [
            "Search", "WindowLayout", .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "PropertyBased", package: "swift-property-based"),
        ],
        path: "tests/libs/swift/system/WindowLayout",
    ),
    .testTarget(
        name: "DiagnosticsTests",
        dependencies: [
            "Diagnostics", "Encoding", "Files", "Processes", "TestSupport", .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/observability/Diagnostics",
    ),
    .testTarget(
        name: "TelemetryTests",
        dependencies: [
            "Encoding", "Errors", "Files", "Telemetry", .product(name: "Configuration", package: "swift-configuration"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "InMemoryLogging", package: "swift-log"),
            .product(name: "InMemoryTracing", package: "swift-distributed-tracing"), .product(name: "Instrumentation", package: "swift-distributed-tracing"),
            .product(name: "Logging", package: "swift-log"), .product(name: "OTel", package: "swift-otel"),
        ],
        path: "tests/libs/swift/observability/Telemetry",
    ),
    .testTarget(
        name: "SPITests",
        dependencies: ["SystemSPI", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/macos/SPI",
    ),
    .testTarget(
        name: "TrustTests",
        dependencies: ["Encoding", "Errors", "Processes", "Trust", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/macos/Trust",
    ),
    .testTarget(
        name: "KeyLayoutTests",
        dependencies: ["Errors", "KeyLayout", "TestSupport", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/macos/KeyLayout",
    ),
    .testTarget(
        name: "DesktopTests",
        dependencies: ["Desktop", "Errors", "KeyLayout", "WindowLayout", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/macos/Desktop",
    ),
    .testTarget(
        name: "WindowServerTests",
        dependencies: [
            "Desktop", "Encoding", "Errors", "Imaging", "PrivateSPI", "TestSupport", "Trust", "WindowLayout", "WindowServer",
            .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/macos/WindowServer",
    ),
    .testTarget(
        name: "DesktopInputTests",
        dependencies: [
            "Desktop", "DesktopInput", "Encoding", "Errors", "KeyLayout", "PrivateSPI", "TestSupport", "WindowServer",
            .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/macos/DesktopInput",
    ),
    .testTarget(
        name: "ApplicationsTests",
        dependencies: ["Applications", .product(name: "InMemoryLogging", package: "swift-log"), .product(name: "Logging", package: "swift-log")],
        path: "tests/libs/swift/macos/Applications",
    ),
    .testTarget(
        name: "AppleEventsTests",
        dependencies: [
            "AppleEvents", "Encoding", "Errors", .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"),
        ],
        path: "tests/libs/swift/macos/AppleEvents",
    ),
    .testTarget(
        name: "AutomationTests",
        dependencies: [
            "AppleEvents", "Applications", "Automation", "AutomationServer", "DarwinExports", "Desktop", "Diagnostics", "Encoding", "Errors", "Host", "KeyLayout",
            "Processes", "RPC", "TestSupport", "WindowLayout", "WindowServer",
            .product(name: "CasePathsCore", package: "swift-case-paths"), .product(name: "Clocks", package: "swift-clocks"),
            .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "PropertyBased", package: "swift-property-based"),
        ],
        path: "tests/libs/swift/macos/Automation",
    ),
    .testTarget(
        name: "DarwinExportsTests",
        dependencies: ["DarwinExports", "DarwinExportsABI", "Encoding", .product(name: "CustomDump", package: "swift-custom-dump")],
        path: "tests/libs/swift/macos/DarwinExports",
    ),
    .testTarget(
        name: "WindowControlTests",
        dependencies: [
            "DesktopInput", "KeyLayout", "TestSupport", "WindowControl", "WindowHUD", "WindowLayout", "WindowServer",
            .product(name: "CasePaths", package: "swift-case-paths"), .product(name: "CasePathsCore", package: "swift-case-paths"),
            .product(name: "Clocks", package: "swift-clocks"), .product(name: "CustomDump", package: "swift-custom-dump"),
        ],
        path: "tests/libs/swift/macos/WindowControl",
    ),
    .testTarget(
        name: "RelayTests",
        dependencies: [
            "Relay", "SnapshotTestSupport", "TestSupport",
            .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
        ],
        path: "tests/products/macos/relay",
    ),
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "Rasm",
    defaultLocalization: "en",
    platforms: [.macOS(.v27)],
    products: (modules.filter { module in module.type != .system } + userInterface + applications + supportTargets).map { module in .library(name: module.name, targets: [module.name]) }
        + sharedLibraries.map { module in .library(name: module.name, type: .dynamic, targets: [module.name]) }
        + plugins.map { plugin in .plugin(name: plugin.name, targets: [plugin.name]) },
    dependencies: [

        // --- [LANGUAGE]

        .package(url: "https://github.com/apple/swift-algorithms", from: "1.2.1"),
        .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.7"),
        .package(url: "https://github.com/pointfreeco/swift-case-paths", from: "1.10.0"),
        .package(url: "https://github.com/apple/swift-collections", from: "1.7.7"),
        .package(url: "https://github.com/swiftlang/swift-syntax", from: "604.0.0"),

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

        // --- [USER_INTERFACE]

        .package(url: "https://github.com/pointfreeco/swift-navigation", from: "2.11.2", traits: ["CasePaths", "CustomDump", "IssueReporting"]),

        // --- [DISTRIBUTION]

        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0-beta.2"),

        // --- [TESTING]

        .package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.1.1"),
        .package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"),
        .package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.2"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.19.7"),
        .package(url: "https://github.com/x-sheep/swift-property-based", from: "2.1.0"),
    ],
    targets: cTargets + macros + plugins + modules + sharedLibraries + userInterface + applications + supportTargets + unexportedSupportTargets + tests,
)

let cTargetNames = Set(cTargets.map(\.name))

for target: Target in package.targets where target.type != .system && target.type != .plugin {
    if !cTargetNames.contains(target.name) {
        target.swiftSettings = swiftSettings + (target.resources == nil && (target.plugins?.isEmpty ?? true) ? [softDeprecations] : []) + (target.swiftSettings ?? [])
        target.dependencies += target.type == .test ? [.product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")] : []
    }
    target.linkerSettings = linkerSettings + (target.linkerSettings ?? [])
}
