// swift-tools-version: 6.4
import CompilerPluginSupport
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let cLanguageStandard = CLanguageStandard.c2x
let languageSwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("Lifetimes"),
    .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
    .unsafeFlags(["-Xcc", "-std=\(cLanguageStandard.rawValue)", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]
let suiteSwiftSettings = languageSwiftSettings + [.unsafeFlags(["-warn-soft-deprecated"])]
let resourceSwiftSettings = languageSwiftSettings + [.treatWarning("UntypedThrows", as: .error)]
let swiftSettings = resourceSwiftSettings + [.unsafeFlags(["-warn-soft-deprecated"])]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]
let silencedWarnings = ["c++98-compat-pedantic", "missing-include-dirs", "padded", "pre-c11-compat", "pre-c23-compat", "selector-type-mismatch", "switch-default"]
let cSettings: [CSetting] = [.treatAllWarnings(as: .error), .enableWarning("everything")] + silencedWarnings.map { warning in .disableWarning(warning) }
let cxxSettings: [CXXSetting] = [.treatAllWarnings(as: .error), .enableWarning("everything")] + silencedWarnings.map { warning in .disableWarning(warning) }
let suiteDependencies = ["TestSupport", "CustomDump", "IssueReportingTestSupport"]
let catalog: [(dependency: Package.Dependency, products: [String])] = [

    // --- [LOCAL]

    (.package(path: "libs/swift/macos/DarwinExports"), ["DarwinExports", "DarwinExportsABI"]), (.package(path: "libs/swift/macos/VisionRecognition"), ["VisionRecognition"]),

    // --- [LANGUAGE]

    (.package(url: "https://github.com/apple/swift-algorithms", from: "1.2.1"), ["Algorithms"]), (.package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.7"), ["AsyncAlgorithms"]),
    (.package(url: "https://github.com/pointfreeco/swift-case-paths", revision: "62b28ae0c444549f8a9ea398fbe3d809937737e8"), ["CasePaths", "CasePathsCore"]),
    (.package(url: "https://github.com/apple/swift-collections", from: "1.7.7"), ["DequeModule", "HashTreeCollections", "HeapModule", "OrderedCollections", "_RopeModule"]),
    (.package(url: "https://github.com/pointfreeco/swift-concurrency-extras", from: "1.4.3"), ["ConcurrencyExtras"]),
    (.package(url: "https://github.com/pointfreeco/swift-identified-collections", from: "1.1.1"), ["IdentifiedCollections"]),
    (
        .package(url: "https://github.com/swiftlang/swift-syntax", from: "604.0.0"),
        ["SwiftBasicFormat", "SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftIfConfig", "SwiftParser", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacros"]
    ), (.package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0"), ["Tagged"]),

    // --- [SYSTEM]

    (.package(url: "https://github.com/apple/swift-configuration", from: "1.6.0", traits: [.defaults, "PropertyList", "Reloading"]), ["Configuration"]),
    (.package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.13.0"), ["ServiceLifecycle", "UnixSignals"]),
    (.package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.3"), ["Subprocess"]),

    // --- [OBSERVABILITY]

    (.package(url: "https://github.com/apple/swift-distributed-tracing", from: "1.8.0"), ["InMemoryTracing", "Instrumentation", "Tracing"]),
    (.package(url: "https://github.com/apple/swift-log", from: "1.18.0"), ["InMemoryLogging", "Logging"]), (.package(url: "https://github.com/apple/swift-metrics", from: "2.13.1"), ["CoreMetrics"]),
    (.package(url: "https://github.com/swift-otel/swift-otel", from: "1.6.1", traits: ["OTLPHTTP"]), ["OTel"]),
    (.package(url: "https://github.com/swift-otel/swift-otel-semantic-conventions", .upToNextMinor(from: "1.44.0"), traits: [.defaults, "Experimental"]), ["OTelSemanticConventions"]),
    (.package(url: "https://github.com/swift-otel/swift-w3c-trace-context", from: "1.0.0"), ["W3CTraceContext"]),

    // --- [DISTRIBUTION]

    (.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0"), ["Sparkle"]),

    // --- [TESTING]

    (.package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.1.1"), ["Clocks"]), (.package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"), ["CustomDump"]),
    (.package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.2"), ["IssueReportingTestSupport"]),
    (.package(url: "https://github.com/x-sheep/swift-property-based", from: "2.1.0"), ["PropertyBased"])
]

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Package.Dependency {
    var identity: String {
        switch kind {
        case .sourceControl(_, let location, _), .fileSystem(_, let location): String(location.split(separator: "/").last ?? "")
        case .registry(let id, _): id
        @unknown default: fatalError("Package.Dependency.Kind \(kind) states no package identity")
        }
    }
}

let packageOf = Dictionary(uniqueKeysWithValues: catalog.flatMap { dependency, products in products.map { product in (product, dependency.identity) } })

func dependency(_ name: String) -> Target.Dependency { packageOf[name].map { package in .product(name: name, package: package) } ?? .target(name: name) }
func library(
    _ name: String, _ path: String, _ dependencies: [String], exclude: [String] = [], swift: [SwiftSetting] = swiftSettings, linker: [LinkerSetting]? = nil, plugins: [Target.PluginUsage]? = nil
) -> Target { .target(name: name, dependencies: dependencies.map(dependency), path: path, exclude: exclude, swiftSettings: swift, linkerSettings: linker, plugins: plugins) }
func suite(of subject: Target, _ dependencies: [String]) -> Target {
    .testTarget(
        name: "\(subject.name)Tests", dependencies: ([subject.name] + suiteDependencies + dependencies).map(dependency), path: subject.path.map { path in "tests/\(path)" },
        swiftSettings: suiteSwiftSettings, linkerSettings: linkerSettings)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let exported: [(target: Target, suite: [String]?)] = [

    // --- [LIBRARIES]

    (library("Pointer", "libs/swift/hid/Pointer", []), nil),
    (library("Keyboard", "libs/swift/hid/Keyboard", ["Containers", "Encoding", "Host", "Algorithms", "CasePaths"]), ["Encoding", "CasePathsCore"]),
    (library("Trackpad", "libs/swift/hid/Trackpad", ["Concurrency", "Encoding", "MacOSSPI", "CasePaths"]), nil),
    (library("Containers", "libs/swift/data/Containers", ["Encoding", "CasePaths", "OrderedCollections"]), nil),
    (library("Search", "libs/swift/text/Search", ["Encoding", "Algorithms", "HeapModule"]), []),
    (library("Encoding", "libs/swift/serialization/Encoding", ["EncodingMacros", "CasePaths"]), ["Processes", "Search", "AsyncAlgorithms", "CasePathsCore", "PropertyBased"]),
    (library("Color", "libs/swift/graphics/Color", ["Encoding", "Algorithms", "CasePaths", "OrderedCollections"]), ["Encoding"]),
    (
        library(
            "Rendering", "libs/swift/graphics/Rendering",
            [
                "Color", "Concurrency", "Containers", "Denoising", "Encoding", "Host", "ImagingLayout", "ShadingLayout", "VectorLayout", "Algorithms", "AsyncAlgorithms", "DequeModule",
                "OrderedCollections", "Tagged"
            ], exclude: ["Metal"], swift: resourceSwiftSettings, plugins: ["InterfaceDigestPlugin", "MetalShaderPlugin"]), ["Encoding", "ImagingLayout", "ShadingLayout", "VectorLayout", "Tagged"]
    ), (library("Concurrency", "libs/swift/system/Concurrency", ["DequeModule"]), ["Clocks"]),
    (library("Files", "libs/swift/system/Files", ["Concurrency", "Encoding", "AsyncAlgorithms", "CasePaths", "CasePathsCore"]), ["Encoding", "Clocks"]),
    (library("Processes", "libs/swift/system/Processes", ["CDarwin", "Concurrency", "Encoding", "Files", "CasePaths", "Subprocess"], linker: [.linkedLibrary("bsm")]), ["Encoding", "Subprocess"]),
    (
        library("Host", "libs/swift/system/Host", ["CDarwin", "Concurrency", "Encoding", "Files", "Processes", "AsyncAlgorithms", "CasePaths", "OrderedCollections"]),
        ["CDarwin", "Encoding", "Processes"]
    ),
    (
        library(
            "JSONRPC", "libs/swift/network/JSONRPC",
            ["Concurrency", "Encoding", "Files", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Clocks", "OTelSemanticConventions", "ServiceLifecycle", "Subprocess", "Tracing", "W3CTraceContext"]),
        ["Encoding", "Search", "AsyncAlgorithms", "CasePathsCore"]
    ),
    (
        library(
            "Applications", "libs/swift/macos/Applications",
            ["CDarwin", "Containers", "Encoding", "Files", "Privacy", "Processes", "Search", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Logging", "OrderedCollections"]),
        ["Encoding", "Search", "CasePathsCore", "PropertyBased"]
    ),
    (
        library(
            "Hosting", "libs/swift/macos/Hosting",
            [
                "Applications", "Concurrency", "Containers", "Encoding", "Files", "Host", "Processes", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Configuration", "CoreMetrics",
                "Instrumentation", "Logging", "OTel", "OTelSemanticConventions", "OrderedCollections", "ServiceLifecycle", "Sparkle", "Subprocess", "Tracing", "UnixSignals"
            ]), ["Encoding", "Files", "Processes", "CasePathsCore", "Configuration", "InMemoryLogging", "InMemoryTracing", "Instrumentation", "Logging", "OTel", "ServiceLifecycle", "Tracing"]
    ),
    (
        library("Desktop", "libs/swift/macos/Desktop", ["Concurrency", "Encoding", "Host", "Keyboard", "Algorithms", "AsyncAlgorithms", "CasePaths", "OrderedCollections", "Tagged"]),
        ["Encoding", "PropertyBased", "Tagged"]
    ),
    (
        library(
            "WindowServer", "libs/swift/macos/WindowServer",
            [
                "Concurrency", "Containers", "Desktop", "Encoding", "Files", "MacOSSPI", "Privacy", "Processes", "Rendering", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "IdentifiedCollections",
                "OrderedCollections", "Tagged"
            ], linker: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("IOSurface")]), ["Desktop", "Encoding", "Privacy", "Rendering", "AsyncAlgorithms", "Tagged"]
    ),
    (
        library(
            "Automation", "libs/swift/macos/Automation",
            [
                "Applications", "Concurrency", "Desktop", "Encoding", "Files", "Host", "Hosting", "JSONRPC", "Keyboard", "Pointer", "Privacy", "Processes", "Rendering", "Search", "VisionRecognition",
                "WindowServer", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "ConcurrencyExtras", "Logging", "OrderedCollections", "ServiceLifecycle", "Subprocess", "Tagged"
            ]),
        [
            "Applications", "Desktop", "Encoding", "Host", "Hosting", "JSONRPC", "Keyboard", "Privacy", "Processes", "Search", "VisionRecognition", "WindowServer", "AsyncAlgorithms", "CasePathsCore",
            "PropertyBased", "Subprocess", "Tagged"
        ]
    ),
    (
        library(
            "WindowControl", "libs/swift/macos/WindowControl",
            [
                "Applications", "Color", "Concurrency", "Desktop", "Effects", "Encoding", "Files", "Interface", "JSONRPC", "Keyboard", "OverlayLayout", "Pointer", "Privacy", "Processes", "Rendering",
                "Search", "ShadingLayout", "Trackpad", "WindowServer", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "IdentifiedCollections", "Logging", "OrderedCollections",
                "ServiceLifecycle", "Tagged"
            ], exclude: ["Metal"], swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin"]),
        [
            "Color", "Concurrency", "Desktop", "Effects", "Encoding", "Interface", "JSONRPC", "Keyboard", "OverlayLayout", "Pointer", "Privacy", "Rendering", "Trackpad", "WindowServer",
            "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Clocks", "Tagged"
        ]
    ),
    (
        library(
            "Interface", "libs/swift/ui/Interface",
            [
                "Color", "Concurrency", "Containers", "Desktop", "Encoding", "Files", "Host", "Keyboard", "Pointer", "Search", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore",
                "ConcurrencyExtras", "HashTreeCollections", "IdentifiedCollections", "Logging", "OrderedCollections", "Tagged", "_RopeModule"
            ], swift: resourceSwiftSettings),
        [
            "Color", "Containers", "Desktop", "Encoding", "Files", "Keyboard", "Pointer", "Search", "AsyncAlgorithms", "CasePathsCore", "Clocks", "ConcurrencyExtras", "IdentifiedCollections",
            "OrderedCollections"
        ]
    ),
    (
        library(
            "Effects", "libs/swift/ui/Effects",
            ["Color", "Concurrency", "EffectsLayout", "Encoding", "ImagingLayout", "Interface", "Rendering", "ShadingLayout", "Algorithms", "ConcurrencyExtras", "Tagged"], exclude: ["Metal"],
            swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin"]), ["EffectsLayout", "Encoding", "Interface", "Rendering"]
    ),
    (
        library(
            "Canvas", "libs/swift/ui/Canvas", ["Color", "Desktop", "Effects", "Encoding", "Interface", "Pointer", "Rendering", "Algorithms", "HeapModule", "OrderedCollections"],
            swift: resourceSwiftSettings), ["Pointer"]
    ), (library("Privacy", "libs/swift/macos/Privacy", ["Concurrency", "Encoding", "Host", "MacOSSPI", "Processes", "AsyncAlgorithms", "CasePaths"]), nil),

    // --- [APPLICATIONS]

    (
        library(
            "Relay", "products/macos/relay",
            [
                "Applications", "Concurrency", "Encoding", "Files", "Hosting", "Interface", "JSONRPC", "Processes", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore",
                "IdentifiedCollections", "Logging", "OrderedCollections", "ServiceLifecycle", "Subprocess", "Tracing"
            ], exclude: ["AGENTS.md", "CLAUDE.md", "RelayMain.swift", "icons"], swift: resourceSwiftSettings + [.defaultIsolation(MainActor.self)]),
        ["CasePathsCore", "Encoding", "Hosting", "Interface", "IdentifiedCollections", "OrderedCollections"]
    ), (library("Rasad", "products/macos/rasad", ["Automation"], exclude: ["icons", "server"]), nil),
    (library("Atelier", "products/apps/adobe/atelier", ["Applications", "Automation"], exclude: ["Info.plist", "icons", "server"]), nil)
]
let darwinExportsSuite: Target = .testTarget(
    name: "DarwinExportsTests", dependencies: (["DarwinExports", "DarwinExportsABI", "VisionRecognition"] + suiteDependencies).map(dependency), path: "tests/libs/swift/macos/DarwinExports",
    swiftSettings: suiteSwiftSettings, linkerSettings: linkerSettings)
let plugins: [Target] = [
    .plugin(name: "InterfaceDigestPlugin", capability: .buildTool(), path: "libs/swift/system/InterfaceDigestPlugin"),
    .plugin(name: "MetalShaderPlugin", capability: .buildTool(), dependencies: [dependency("MetalCompiler")], path: "libs/swift/graphics/MetalShaderPlugin")
]
let unexported: [(target: Target, suite: [String]?)] = [

    // --- [NATIVE]

    (.systemLibrary(name: "CDarwin", path: "libs/swift/system/CDarwin"), nil), (.systemLibrary(name: "Denoising", path: "libs/cpp/graphics/denoising"), nil),
    (.systemLibrary(name: "EffectsLayout", path: "libs/cpp/graphics/effects", pkgConfig: "openpbr-bsdf"), nil),
    (
        .target(
            name: "ImagingLayout", dependencies: ["ShadingLayout"], path: "libs/cpp/graphics/imaging", exclude: ["analysis", "color", "finish", "optics", "present", "procedural"],
            publicHeadersPath: ".", cSettings: cSettings), nil
    ),
    (
        .target(
            name: "MacOSSPI", path: "libs/swift/macos/MacOSSPI", cSettings: cSettings, cxxSettings: cxxSettings + [.unsafeFlags(["-std=c++26"])],
            linkerSettings: [
                .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("CoreServices"), .linkedFramework("IOKit"), .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .unsafeFlags([
                    "-Xlinker", "-F/System/Library/PrivateFrameworks", "-Xlinker", "-weak_framework", "-Xlinker", "SkyLight", "-Xlinker", "-weak_framework", "-Xlinker", "TCC", "-Xlinker",
                    "-weak_framework", "-Xlinker", "MultitouchSupport", "-Xlinker", "-weak_framework", "-Xlinker", "WindowManagement"
                ])
            ]), nil
    ), (.systemLibrary(name: "OverlayLayout", path: "libs/swift/macos/OverlayLayout"), nil), (.systemLibrary(name: "ShadingLayout", path: "libs/cpp/graphics/shading"), nil),
    (.systemLibrary(name: "VectorLayout", path: "libs/cpp/graphics/vector"), nil),

    // --- [PLUGINS_AND_MACROS]

    (
        .executableTarget(
            name: "MetalCompiler", dependencies: ["Concurrency", "Files", "Subprocess"].map(dependency), path: "libs/swift/graphics/MetalCompiler", swiftSettings: swiftSettings,
            linkerSettings: linkerSettings), nil
    ),
    (
        .macro(
            name: "EncodingMacros",
            dependencies: ["SwiftBasicFormat", "SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftIfConfig", "SwiftParser", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacros"].map(dependency),
            path: "libs/swift/serialization/EncodingMacros", swiftSettings: swiftSettings, linkerSettings: linkerSettings), nil
    ),

    // --- [SUPPORT]

    (library("TestSupport", "tests/support/swift/TestSupport", ["Algorithms", "Files", "ImagingLayout"], swift: suiteSwiftSettings), nil)
]

let package = Package(
    name: "Rasm", defaultLocalization: "en", platforms: [.macOS(.v27)],
    products: exported.map { module in .library(name: module.target.name, targets: [module.target.name]) } + plugins.map { plugin in .plugin(name: plugin.name, targets: [plugin.name]) },
    dependencies: catalog.map(\.dependency),
    targets: exported.map(\.target) + plugins + unexported.map(\.target) + [darwinExportsSuite]
        + (exported + unexported).compactMap { module in module.suite.map { dependencies in suite(of: module.target, dependencies) } }, cLanguageStandard: cLanguageStandard)
