// swift-tools-version: 6.4
import CompilerPluginSupport
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let cDialect = "-std=c2y"
let nativeInclude = "-I\(Context.packageDirectory)/libs/cpp"
let disabledClangWarnings = [
    "align-mismatch", "c++98-compat-pedantic", "c23-extensions", "lifetime-safety-lifetimebound-violation", "missing-designated-field-initializers", "missing-include-dirs",
    "objc-missing-property-synthesis", "padded", "pre-c11-compat", "pre-c23-compat", "selector-type-mismatch", "shadow-header", "switch-default", "thread-safety-negative"
]
let cSettings: [CSetting] = [.unsafeFlags([cDialect]), .treatAllWarnings(as: .error), .enableWarning("everything")] + disabledClangWarnings.map { .disableWarning($0) }
let cxxSettings: [CXXSetting] = [.unsafeFlags(["-std=c++2d"]), .treatAllWarnings(as: .error), .enableWarning("everything")] + disabledClangWarnings.map { .disableWarning($0) }
let libcxx = Context.environment["LIBCXX_HEADERS"].map { headers in
    ["-nostdinc++", "-fexperimental-library", "-isystem", headers, "-imacros", "c++/v1/__config_site", "-D_LIBCPP_ASSERTION_SEMANTIC=_LIBCPP_ASSERTION_SEMANTIC_ENFORCE"]
}
let layoutSettings: [CXXSetting] =
    cxxSettings + [.unsafeFlags([nativeInclude, "-fno-cxx-modules"] + (libcxx ?? [])), .disableWarning("nullability-extension"), .disableWarning("unused-command-line-argument")]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

let languageSwiftSettings: [SwiftSetting] = [

    // --- [UPCOMING_FEATURES]

    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),

    // --- [EXPERIMENTAL_FEATURES]

    .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"),

    // --- [DIAGNOSTICS]

    .strictMemorySafety(), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error),
    .treatWarning("StrictLanguageFeatures", as: .error),

    // --- [CLANG_IMPORTER]

    .unsafeFlags(["-Xfrontend", "-no-parallel-scan", "-Xcc", cDialect, "-Xcc", nativeInclude, "-Xcc", "--system-header-prefix=Sparkle/"])
]
let softDeprecations = SwiftSetting.unsafeFlags(["-warn-soft-deprecated"])
let resourceSwiftSettings = languageSwiftSettings + [expressionScopes(1_000), .treatWarning("UntypedThrows", as: .error)]
let suiteSwiftSettings = languageSwiftSettings + [expressionScopes(10_000)]
let swiftSettings = resourceSwiftSettings + [softDeprecations]

let suiteDependencies = ["Fixtures", "TestSupport", "CustomDump", "IssueReportingTestSupport"]
let catalog: [(dependency: Package.Dependency, products: [String])] = [

    // --- [ALGORITHMS]

    (.package(url: "https://github.com/apple/swift-algorithms", from: "1.2.1"), ["Algorithms"]), (.package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.7"), ["AsyncAlgorithms"]),

    // --- [COLLECTIONS]

    (.package(url: "https://github.com/apple/swift-collections", from: "1.7.8"), ["DequeModule", "HashTreeCollections", "HeapModule", "OrderedCollections", "_RopeModule"]),
    (.package(url: "https://github.com/pointfreeco/swift-identified-collections", from: "1.1.1"), ["IdentifiedCollections"]),

    // --- [COMPILER]

    (
        .package(url: "https://github.com/swiftlang/swift-syntax", from: "604.0.0"),
        ["SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftIfConfig", "SwiftParser", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacroExpansion", "SwiftSyntaxMacros"]
    ),

    // --- [CONFIGURATION]

    (.package(url: "https://github.com/apple/swift-configuration", from: "1.6.0", traits: [.defaults, "PropertyList", "Reloading"]), ["Configuration"]),

    // --- [DISTRIBUTION]

    (.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.1"), ["Sparkle"]),

    // --- [LANGUAGE]

    (.package(url: "https://github.com/pointfreeco/swift-case-paths", from: "1.11.1"), ["CasePaths", "CasePathsCore"]),
    (.package(url: "https://github.com/pointfreeco/swift-concurrency-extras", from: "1.4.3"), ["ConcurrencyExtras"]),
    (.package(url: "https://github.com/gohanlon/swift-memberwise-init-macro", from: "1.0.0"), ["MemberwiseInit"]),
    (.package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0"), ["Tagged"]),

    // --- [NETWORK]

    (.package(url: "https://github.com/apple/swift-nio", from: "2.106.1"), ["NIOCore", "NIOFoundationEssentialsCompat", "NIOPosix", "NIOTestUtils"]),

    // --- [OBSERVABILITY]

    (.package(url: "https://github.com/apple/swift-distributed-tracing", from: "1.8.0"), ["InMemoryTracing", "Instrumentation", "Tracing"]),
    (.package(url: "https://github.com/apple/swift-log", from: "1.18.0"), ["InMemoryLogging", "Logging"]),
    (.package(url: "https://github.com/apple/swift-metrics", from: "2.13.1"), ["CoreMetrics", "Metrics"]),
    (.package(url: "https://github.com/swift-otel/swift-otel", from: "1.6.1", traits: ["OTLPHTTP"]), ["OTel"]),
    (.package(url: "https://github.com/swift-otel/swift-otel-semantic-conventions", .upToNextMinor(from: "1.44.0"), traits: [.defaults, "Experimental"]), ["OTelSemanticConventions"]),

    // --- [PROCESS_LIFECYCLE]

    (.package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.13.0"), ["ServiceLifecycle", "UnixSignals"]),
    (.package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.3"), ["Subprocess"]),

    // --- [TESTING]

    (.package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"), ["CustomDump"]),
    (.package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.2"), ["IssueReportingTestSupport"]),
    (.package(url: "https://github.com/x-sheep/swift-property-based", from: "2.1.0"), ["PropertyBased"]),

    // --- [TIME]

    (.package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.1.2"), ["Clocks"])
]
let packageOf = Dictionary(uniqueKeysWithValues: catalog.flatMap { dependency, products in products.map { product in (product, dependency.identity) } })

// --- [TYPES] ---------------------------------------------------------------------------

struct Suite: ExpressibleByArrayLiteral {
    let dependencies: [String]
    let metal: [String]?
    let resources: [Resource]

    init(_ dependencies: [String], metal: [String]? = nil, resources: [Resource] = []) { (self.dependencies, self.metal, self.resources) = (dependencies, metal, resources) }

    init(arrayLiteral elements: String...) { self.init(elements) }
}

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

func expressionScopes(_ limit: Int) -> SwiftSetting { .unsafeFlags(["-warn-long-expression-type-checking-scopes", "\(limit)"].flatMap { ["-Xfrontend", $0] }) }

func dependency(_ name: String) -> Target.Dependency { packageOf[name].map { package in .product(name: name, package: package) } ?? .target(name: name) }

func library(
    _ name: String, _ path: String, _ dependencies: [String], exclude: [String] = [], resources: [Resource]? = nil, packageAccess: Bool = true, swift: [SwiftSetting] = swiftSettings,
    linker: [LinkerSetting]? = nil, plugins: [Target.PluginUsage]? = nil
) -> Target {
    .target(
        name: name, dependencies: dependencies.map(dependency), path: path, exclude: exclude, resources: resources, packageAccess: packageAccess, swiftSettings: swift, linkerSettings: linker,
        plugins: plugins)
}

func layout(_ name: String, _ path: String, _ dependencies: [String] = [], exclude: [String], sources: [String], c: [CSetting]? = nil) -> Target {
    .target(name: name, dependencies: dependencies.map(dependency), path: path, exclude: exclude, sources: sources, publicHeadersPath: ".", cSettings: c, cxxSettings: layoutSettings)
}

func suites(of subject: Target, at folder: String? = nil, _ suite: Suite) -> [Target] {
    let path = folder ?? subject.path.map { "tests/\($0)" }
    func target(_ name: String, at path: String?, _ dependencies: [String], exclude: [String] = [], resources: [Resource] = [], linker: [LinkerSetting] = []) -> Target {
        .testTarget(
            name: name, dependencies: ([subject.name] + suiteDependencies.filter { $0 != subject.name } + dependencies).map(dependency), path: path, exclude: exclude, resources: resources,
            swiftSettings: suiteSwiftSettings + (resources.isEmpty ? [softDeprecations] : []), linkerSettings: linkerSettings + linker)
    }
    let metal = suite.metal.map { target("\(subject.name)MetalTests", at: path.map { "\($0)/Metal" }, $0, linker: [.linkedFramework("Metal")]) }
    return [target("\(subject.name)Tests", at: path, suite.dependencies, exclude: metal.map { _ in ["Metal"] } ?? [], resources: suite.resources)] + [metal].compactMap(\.self)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let exported: [(target: Target, suite: Suite?)] = [

    // --- [APPLICATIONS]

    (library("Atelier", "products/apps/adobe/atelier", ["Applications", "Automation"], exclude: ["Info.plist", "icons", "server"], packageAccess: false), nil),
    (
        library(
            "Inspector", "products/macos/inspector", ["AccessibilityControl", "Applications", "Concurrency", "Desktop", "Encoding", "Interface", "Privacy", "PrivacyUI", "Processes"],
            exclude: ["Info.plist", "InspectorMain.swift", "icons"], packageAccess: false, swift: swiftSettings + [.defaultIsolation(MainActor.self)]), nil
    ), (library("Rasad", "products/macos/rasad", ["Automation"], exclude: ["icons", "server"], packageAccess: false), nil),
    (
        library(
            "Relay", "products/macos/relay",
            [
                "Applications", "Color", "Concurrency", "Encoding", "Files", "Host", "Hosting", "Interface", "JSONRPC", "Processes", "RelayWidget", "Algorithms", "AsyncAlgorithms", "CasePaths",
                "CasePathsCore", "IdentifiedCollections", "Instrumentation", "Logging", "MemberwiseInit", "OrderedCollections", "ServiceLifecycle", "Subprocess", "Tracing"
            ], exclude: ["AGENTS.md", "CLAUDE.md", "icons", "Relay.entitlements", "RelayMain.swift", "Widget"], packageAccess: false, swift: resourceSwiftSettings + [.defaultIsolation(MainActor.self)]
        ), ["Concurrency", "Encoding", "Interface", "AsyncAlgorithms", "CasePathsCore", "IdentifiedCollections", "InMemoryTracing", "OrderedCollections", "Subprocess", "Tracing"]
    ), (library("RelayWidget", "products/macos/relay/Widget", ["ColorUI", "MemberwiseInit"], exclude: ["Info.plist", "RelayWidgetMain.swift"], packageAccess: false), nil),

    // --- [DATA]

    (library("Containers", "libs/swift/data/Containers", ["Encoding", "CasePaths"]), ["CasePathsCore", "PropertyBased"]),

    // --- [GRAPHICS]

    (
        library("Color", "libs/swift/graphics/Color", ["Encoding", "Algorithms", "CasePaths", "IdentifiedCollections", "MemberwiseInit", "OrderedCollections"]),
        ["Algorithms", "IdentifiedCollections", "OrderedCollections"]
    ),
    (
        library(
            "Imaging", "libs/swift/graphics/Imaging",
            ["Color", "Concurrency", "Containers", "Host", "ImagingLayout", "ReconstructionLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "Algorithms", "AsyncAlgorithms", "MemberwiseInit", "OrderedCollections"],
            swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin", "PresetsPlugin"]), Suite(["Host", "Rendering", "PropertyBased"], metal: ["Host", "ImagingLayout", "ReconstructionLayout", "Rendering", "ShadingLayout"])
    ),
    (
        library(
            "Materials", "libs/swift/graphics/Materials",
            ["Concurrency", "Encoding", "Imaging", "ImagingLayout", "MaterialsLayout", "Meshes", "Rendering", "SchedulingLayout", "ShadingLayout", "VectorLayout", "AsyncAlgorithms", "MemberwiseInit", "OrderedCollections"], plugins: ["InterfaceDigestPlugin"]
        ), Suite(["MaterialsLayout", "Meshes", "Rendering"], metal: ["MaterialsLayout", "Rendering", "ShadingLayout", "OrderedCollections"])
    ),
    (
        library(
            "Rendering", "libs/swift/graphics/Rendering",
            [
                "Concurrency", "Containers", "Denoising", "Encoding", "SchedulingLayout", "ShadingLayout", "Algorithms", "AsyncAlgorithms", "CasePaths", "DequeModule", "HashTreeCollections",
                "MemberwiseInit", "OrderedCollections", "Tagged"
            ], exclude: ["Metal"], swift: resourceSwiftSettings, plugins: ["InterfaceDigestPlugin", "MetalShaderPlugin", "PresetsPlugin"]),
        Suite(["Concurrency", "SchedulingLayout", "ShadingLayout", "Tagged"], metal: ["Concurrency", "SchedulingLayout", "ShadingLayout", "AsyncAlgorithms"])
    ),
    (
        library(
            "Vector", "libs/swift/graphics/Vector", ["Concurrency", "Imaging", "Rendering", "SchedulingLayout", "ShadingLayout", "VectorLayout", "Algorithms", "MemberwiseInit"],
            swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin", "PresetsPlugin"]), Suite(["Rendering", "VectorLayout"], metal: ["Rendering", "VectorLayout"])
    ),

    // --- [HID]

    (library("Keyboard", "libs/swift/hid/Keyboard", ["Concurrency", "Containers", "Encoding", "Host", "Algorithms", "AsyncAlgorithms", "CasePaths", "MemberwiseInit"]), ["CasePathsCore"]),
    (library("Pointer", "libs/swift/hid/Pointer", ["MemberwiseInit"]), []),
    (library("Trackpad", "libs/swift/hid/Trackpad", ["Concurrency", "Encoding", "MacOSSPI", "Pointer", "CasePaths", "MemberwiseInit"]), ["Pointer"]),

    // --- [MACOS]

    (
        library(
            "AccessibilityControl", "libs/swift/macos/AccessibilityControl",
            ["Concurrency", "Containers", "Desktop", "Encoding", "MacOSSPI", "Privacy", "Processes", "Algorithms", "CasePaths", "CasePathsCore", "DequeModule", "MemberwiseInit", "OrderedCollections"]),
        ["Concurrency", "Processes", "AsyncAlgorithms", "PropertyBased"]
    ),
    (
        library(
            "Applications", "libs/swift/macos/Applications",
            [
                "CDarwin", "Concurrency", "Containers", "Encoding", "Files", "Privacy", "Processes", "Search", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Logging",
                "MemberwiseInit", "OrderedCollections"
            ]), ["Concurrency", "Encoding", "Processes", "Search", "CasePathsCore", "PropertyBased", "Subprocess"]
    ),
    (
        library(
            "Automation", "libs/swift/macos/Automation",
            [
                "AccessibilityControl", "Applications", "Concurrency", "Containers", "Desktop", "Encoding", "Files", "Host", "Hosting", "Imaging", "JSONRPC", "Keyboard", "Pointer", "Privacy",
                "Processes", "Rendering", "Search", "WindowServer", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "ConcurrencyExtras", "IdentifiedCollections", "Logging",
                "MemberwiseInit", "OrderedCollections", "ServiceLifecycle", "Subprocess", "Tagged", "VisionRecognition"
            ]),
        Suite(
            [
                "AccessibilityControl", "Applications", "Concurrency", "Desktop", "Encoding", "Files", "JSONRPC", "Keyboard", "Processes", "Search", "WindowServer", "AsyncAlgorithms", "CasePathsCore",
                "IdentifiedCollections", "Clocks", "OrderedCollections", "PropertyBased", "Subprocess"
            ], resources: [.copy("server-messages.json")])
    ),
    (
        library(
            "Desktop", "libs/swift/macos/Desktop",
            ["Concurrency", "Encoding", "Host", "Keyboard", "Algorithms", "AsyncAlgorithms", "CasePaths", "IdentifiedCollections", "MemberwiseInit", "OrderedCollections", "Tagged"]),
        ["IdentifiedCollections", "PropertyBased", "Tagged"]
    ),
    (
        library(
            "Hosting", "libs/swift/macos/Hosting",
            [
                "Applications", "CDarwin", "Concurrency", "Containers", "Encoding", "Files", "Host", "Processes", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Configuration",
                "CoreMetrics", "Instrumentation", "Logging", "MemberwiseInit", "OrderedCollections", "OTel", "OTelSemanticConventions", "ServiceLifecycle", "Sparkle", "Subprocess", "Tracing",
                "UnixSignals"
            ]), ["Encoding", "Files", "Processes", "CasePathsCore", "Clocks", "Configuration", "InMemoryLogging", "InMemoryTracing", "Instrumentation", "Logging", "OTel", "ServiceLifecycle"]
    ),
    (
        library("NowPlaying", "libs/swift/macos/NowPlaying", ["Concurrency", "Encoding", "Processes", "AsyncAlgorithms", "MemberwiseInit", "Subprocess"]),
        ["Concurrency", "Processes", "CasePathsCore", "Subprocess"]
    ),
    (
        library(
            "Privacy", "libs/swift/macos/Privacy", ["Concurrency", "Encoding", "Host", "MacOSSPI", "Processes", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Subprocess"],
            swift: resourceSwiftSettings), ["Processes", "CasePathsCore"]
    ), (library("PrivacyUI", "libs/swift/macos/PrivacyUI", ["Concurrency", "Interface", "Privacy", "MemberwiseInit"], swift: resourceSwiftSettings), ["Privacy"]),
    (library("VisionRecognition", "libs/swift/macos/VisionRecognition", ["Encoding", "Algorithms", "CasePaths"]), []),
    (
        library(
            "WindowControl", "libs/swift/macos/WindowControl",
            [
                "AccessibilityControl", "Applications", "Color", "Concurrency", "Containers", "Desktop", "Effects", "Encoding", "Files", "Host", "Imaging", "Interface", "JSONRPC", "Keyboard", "OverlayLayout",
                "Pointer", "Privacy", "Processes", "Rendering", "Search", "ShadingLayout", "Trackpad", "WindowServer", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Clocks",
                "IdentifiedCollections", "Logging", "MemberwiseInit", "OrderedCollections", "ServiceLifecycle", "Tagged"
            ], exclude: ["Metal"], swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin"]),
        Suite(
            [
                "Concurrency", "Desktop", "Effects", "Encoding", "Files", "Interface", "Keyboard", "OverlayLayout", "Pointer", "Processes", "Rendering", "Trackpad", "WindowServer", "AsyncAlgorithms", "CasePaths",
                "CasePathsCore", "IdentifiedCollections", "OrderedCollections", "PropertyBased", "Tagged"
            ], metal: ["Color", "Desktop", "Effects", "Interface", "OverlayLayout", "Rendering", "WindowServer", "AsyncAlgorithms"])
    ),
    (
        library(
            "WindowServer", "libs/swift/macos/WindowServer",
            [
                "AccessibilityControl", "Concurrency", "Containers", "Desktop", "Encoding", "Files", "Host", "Imaging", "MacOSSPI", "Privacy", "Processes", "Rendering", "Algorithms",
                "AsyncAlgorithms", "CasePaths", "CasePathsCore", "IdentifiedCollections", "MemberwiseInit", "OrderedCollections", "Tagged"
            ], linker: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("IOSurface")]),
        Suite(
            ["AccessibilityControl", "Concurrency", "Desktop", "Encoding", "MacOSSPI", "AsyncAlgorithms", "CasePathsCore", "IdentifiedCollections", "Tagged"],
            metal: ["Encoding", "Imaging", "Rendering"])
    ),

    // --- [NETWORK]

    (
        library(
            "JSONRPC", "libs/swift/network/JSONRPC",
            [
                "Concurrency", "Encoding", "Files", "Processes", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "MemberwiseInit", "Metrics", "NIOCore", "NIOFoundationEssentialsCompat", "NIOPosix",
                "OTelSemanticConventions", "ServiceLifecycle", "Subprocess", "Tracing"
            ]), ["Concurrency", "Encoding", "Files", "AsyncAlgorithms", "CasePathsCore", "Clocks", "NIOCore", "NIOPosix", "NIOTestUtils", "Subprocess"]
    ),

    // --- [SERIALIZATION]

    (
        library("Encoding", "libs/swift/serialization/Encoding", ["EncodingMacros", "CasePaths", "MemberwiseInit"]),
        [
            "EncodingMacros", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "PropertyBased", "SwiftDiagnostics", "SwiftIfConfig", "SwiftParser", "SwiftSyntax", "SwiftSyntaxMacroExpansion",
            "SwiftSyntaxMacros"
        ]
    ),

    // --- [SYSTEM]

    (library("Concurrency", "libs/swift/system/Concurrency", ["MemberwiseInit", "OrderedCollections"]), ["AsyncAlgorithms", "Clocks", "MemberwiseInit"]),
    (
        library("Disks", "libs/swift/system/Disks", ["CDarwin", "Concurrency", "Encoding", "Files", "Processes", "CasePaths", "IdentifiedCollections", "MemberwiseInit"]),
        ["Concurrency", "Files", "Processes"]
    ),
    (
        library("Files", "libs/swift/system/Files", ["Concurrency", "Encoding", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "MemberwiseInit"]),
        ["Concurrency", "Encoding", "CasePathsCore", "Clocks"]
    ),
    (
        library("Host", "libs/swift/system/Host", ["CDarwin", "Concurrency", "Encoding", "Files", "Processes", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "MemberwiseInit"]),
        ["Processes", "AsyncAlgorithms"]
    ),
    (
        library(
            "Processes", "libs/swift/system/Processes", ["CDarwin", "Concurrency", "Encoding", "Files", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "MemberwiseInit", "Subprocess"],
            linker: [.linkedLibrary("bsm")]), ["Concurrency", "Encoding", "Files", "CasePathsCore", "Clocks", "Subprocess"]
    ),

    // --- [TEST_SUPPORT]

    (library("Fixtures", "tests/support/swift/Fixtures", ["MemberwiseInit"]), nil),

    // --- [TEXT]

    (library("Search", "libs/swift/text/Search", ["Encoding", "Algorithms", "CasePaths", "MemberwiseInit"]), ["Encoding", "PropertyBased"]),

    // --- [UI]

    (
        library(
            "Canvas", "libs/swift/ui/Canvas",
            [
                "Color", "ColorUI", "Concurrency", "Containers", "Desktop", "Effects", "Host", "Imaging", "Interface", "Pointer", "Rendering", "Algorithms", "CasePaths", "HeapModule", "MemberwiseInit",
                "OrderedCollections", "Tagged"
            ], swift: resourceSwiftSettings), Suite(["Effects", "Interface", "Pointer", "Algorithms", "OrderedCollections"], metal: [])
    ), (library("ColorUI", "libs/swift/ui/Color", ["Color"]), nil),
    (
        library(
            "Effects", "libs/swift/ui/Effects",
            [
                "ChartsLayout", "Color", "ColorUI", "Concurrency", "Containers", "EffectsLayout", "Host", "Imaging", "ImagingLayout", "Interface", "ReconstructionLayout", "Rendering", "SchedulingLayout", "ShadingLayout",
                "SimulationLayout", "Vector", "VectorLayout", "ViewportLayout", "Algorithms", "CasePaths", "CasePathsCore", "ConcurrencyExtras", "MemberwiseInit"
            ], exclude: ["Metal"], swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin", "PresetsPlugin"]),
        Suite(
            ["EffectsLayout", "Imaging", "ImagingLayout", "Interface", "Rendering", "SchedulingLayout", "ShadingLayout", "SimulationLayout", "Tagged"],
            metal: ["ChartsLayout", "Color", "Concurrency", "EffectsLayout", "Imaging", "ImagingLayout", "Rendering", "ShadingLayout", "SimulationLayout", "Vector", "VectorLayout"])
    ),
    (
        library(
            "Interface", "libs/swift/ui/Interface",
            [
                "Color", "ColorUI", "Concurrency", "Containers", "Desktop", "Encoding", "Files", "Keyboard", "Pointer", "Search", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore",
                "Clocks", "ConcurrencyExtras", "HashTreeCollections", "IdentifiedCollections", "Logging", "MemberwiseInit", "OrderedCollections", "Tagged", "_RopeModule"
            ], resources: [.copy("Input/Editors/highlightjs")], swift: resourceSwiftSettings),
        [
            "Color", "Concurrency", "Desktop", "Encoding", "Files", "Keyboard", "Pointer", "Search", "Algorithms", "AsyncAlgorithms", "CasePathsCore", "Clocks", "IdentifiedCollections",
            "OrderedCollections", "PropertyBased", "Tagged"
        ]
    ),
    (
        library(
            "Viewport", "libs/swift/ui/Viewport",
            [
                "Concurrency", "Effects", "EffectsLayout", "Imaging", "Interface", "Materials", "MaterialsLayout", "Meshes", "Pointer", "ReconstructionLayout", "Rendering", "ShadingLayout", "Vector",
                "VectorLayout", "ViewportLayout", "Algorithms", "IdentifiedCollections", "MemberwiseInit", "OrderedCollections"
            ], swift: resourceSwiftSettings), Suite([], metal: ["Concurrency", "Effects", "Meshes", "Rendering", "ShadingLayout", "ViewportLayout", "IdentifiedCollections"])
    )
]

let layouts: [Target] = [
    layout(
        "ChartsLayout", "libs/cpp/graphics/charts", ["SchedulingLayout", "ShadingLayout", "VectorLayout"],
        exclude: ["cells.metal", "flow.metal", "marks.metal", "series.metal"],
        sources: ["plans.cpp"]),
    .systemLibrary(name: "Denoising", path: "libs/cpp/graphics/denoising"),
    .systemLibrary(name: "Meshes", path: "libs/cpp/geometry/meshes"),
    layout(
        "EffectsLayout", "libs/cpp/graphics/effects", ["ChartsLayout", "ImagingLayout", "ReconstructionLayout", "SchedulingLayout", "ShadingLayout", "ViewportLayout"],
        exclude: [
            "charts.metal", "environment", "ground/cover.json", "ground/cover.metal", "ground/weather.json", "ground/weather.metal", "imaging", "layers/backgrounds.json", "layers/drawing.metal",
            "layers/indirect_light.metal", "luminance.metal", "particles/populations.metal", "particles/splats.metal", "particles/sprites.json", "particles/sprites.metal", "sky/air.json", "sky/air.metal", "sky/aurora.metal",
            "sky/clouds.json", "sky/clouds.metal", "sky/fog.metal", "sky/halos.metal", "sky/lightning.json", "sky/lightning.metal", "sky/picture.metal", "sky/star_field.json", "sky/stars.json",
            "sky/stars.metal", "transitions/shatter.metal", "transitions/transitions.metal", "volumes/fire.json", "volumes/fire.metal", "volumes/scene.json", "volumes/scene.metal",
            "water/drops.json", "water/drops.metal", "water/precipitation.json", "water/precipitation.metal", "water/surface.metal"
        ],
        sources: [
            "ground/cover.cpp", "ground/weather.cpp", "layers/drawing.cpp", "layers/indirect_light.cpp", "particles/splats.cpp", "particles/sprites.cpp", "sky/aurora.cpp", "sky/clouds.cpp", "sky/ephemeris.cpp",
            "sky/lightning.cpp", "sky/picture.cpp", "sky/soundings.cpp", "transitions/scene.cpp", "volumes/scene.cpp", "water/drops.cpp", "water/precipitation.cpp", "water/surface.cpp"
        ]),
    layout(
        "ImagingLayout", "libs/cpp/graphics/imaging", ["SchedulingLayout", "ShadingLayout"],
        exclude: [
            "analysis/differences.metal", "analysis/light_rigs.json", "analysis/lighting.metal", "analysis/measurement.metal", "analysis/motion_layers.metal", "analysis/optical_flow.metal",
            "analysis/overlays.metal", "analysis/pyramids.metal", "analysis/reference_lighting.json", "analysis/reference_lighting.metal", "analysis/scores.metal", "analysis/sorting.metal",
            "analysis/stripes.metal", "analysis/structure_tensor.metal", "camera/aperture.json", "camera/defocus.json", "camera/defocus.metal", "camera/diffraction.json", "camera/diffraction.metal",
            "camera/exposure.json", "camera/flares.json", "camera/flares.metal", "camera/glare.json", "camera/glare.metal", "camera/lens.json", "camera/lens.metal", "camera/motion_blur.metal", "camera/sensors.json",
            "camera/sensors.metal", "camera/vignetting.metal", "color/chroma_subsampling.metal", "color/dither.metal", "color/gain_maps.metal", "color/gamuts.json", "color/grading.json", "color/layers.metal",
            "color/matching.json", "color/matching.metal", "color/program.metal", "color/tone.json", "film/burn.json", "film/burn.metal", "film/damage.json", "film/damage.metal", "film/emulsions.json", "film/emulsions.metal",
            "film/frame.json", "film/light_leaks.json", "film/light_leaks.metal", "film/stocks.json", "filters/blur.metal", "filters/convolution.metal", "filters/distance_transform.metal",
            "filters/downsampling.metal", "filters/edges.metal", "filters/guided.metal", "filters/local_tone.metal", "filters/morphology.metal", "filters/neural_network.metal",
            "filters/repair.metal", "filters/restoration.metal", "masks/foreground.metal", "masks/keying.metal", "masks/selection.metal", "masks/sky_segmentation.metal", "painting/brush.metal",
            "painting/glyphs.json", "painting/glyphs.metal", "painting/hatching.metal", "painting/kuwahara.json", "painting/kuwahara.metal", "painting/mosaics.json", "painting/mosaics.metal",
            "painting/paint.json", "painting/paint.metal", "painting/stippling.json", "painting/stippling.metal", "patterns/density.metal", "patterns/noise.metal", "patterns/ornament.metal",
            "patterns/ramps.metal", "patterns/shapes.metal", "presentation.metal", "print/copying.json", "print/copying.metal", "print/halftones.json", "print/halftones.metal", "print/inks.json",
            "print/inks.metal", "print/paper.json", "print/paper.metal", "print/processes.json", "print/processes.metal", "print/proof.json", "print/tearing.json", "relief/erosion.metal",
            "relief/heights.metal", "relief/outlines.metal", "relief/regions.metal", "relief/sky_view.metal", "relief/transport.metal", "relighting.metal", "video/codecs.json", "video/codecs.metal",
            "video/displays.json", "video/displays.metal", "video/glitch.metal", "video/signals.json", "video/signals.metal", "warping/pixel_sort.metal", "warping/resampling.metal",
            "warping/strokes.metal"
        ],
        sources: [
            "pixel_format.m", "analysis/differences.cpp", "analysis/lighting.cpp", "analysis/measurement.cpp", "analysis/motion_layers.cpp", "analysis/optical_flow.cpp", "analysis/sorting.cpp",
            "analysis/stripes.cpp", "analysis/structure_tensor.cpp", "camera/defocus.cpp", "camera/diffraction.cpp", "camera/flares.cpp", "camera/glare.cpp", "camera/motion_blur.cpp",
            "camera/sensors.cpp", "color/aces.cpp", "color/dither.cpp", "color/grading.cpp", "color/layers.cpp", "color/matching.cpp", "film/burn.cpp", "film/photograph.cpp", "filters/blur.cpp",
            "filters/convolution.cpp", "filters/distance_transform.cpp", "filters/edges.cpp", "filters/guided.cpp", "filters/local_tone.cpp", "filters/morphology.cpp", "filters/neural_network.cpp",
            "filters/repair.cpp", "filters/restoration.cpp", "masks/foreground.cpp", "masks/selection.cpp", "masks/sky_segmentation.cpp", "painting/glyphs.cpp", "painting/hatching.cpp",
            "painting/kuwahara.cpp", "painting/mosaics.cpp", "painting/paint.cpp", "painting/stippling.cpp", "patterns/fields.cpp", "patterns/density.cpp", "patterns/ornament.cpp", "print/copying.cpp", "print/paper.cpp", "print/proof.cpp",
            "relief/erosion.cpp", "relief/measurement.cpp", "relief/padding.cpp", "relighting.cpp", "video/codecs.cpp", "video/glitch.cpp", "video/playback.cpp", "warping/meshes.cpp",
            "warping/pixel_sort.cpp", "warping/resampling.cpp", "warping/strokes.cpp"
        ], c: cSettings + [.unsafeFlags([nativeInclude])]),
    .systemLibrary(name: "MaterialsLayout", path: "libs/cpp/graphics/materials"),
    layout(
        "ReconstructionLayout", "libs/cpp/graphics/reconstruction", ["SchedulingLayout", "ShadingLayout"],
        exclude: ["frames.mm", "history.metal"],
        sources: ["history.cpp"]),
    layout(
        "SchedulingLayout", "libs/cpp/graphics/scheduling", ["ShadingLayout"],
        exclude: ["ordering.metal"],
        sources: ["clock.m", "ordering.cpp", "pace.cpp"], c: cSettings + [.unsafeFlags([nativeInclude])]),
    layout(
        "ShadingLayout", "libs/cpp/graphics/shading",
        exclude: [
            "climate.json", "fields/ornament.json", "fields/paper.json", "fields/preparation.metal", "fields/section.json", "fields/symmetry.json", "weather.json"
        ],
        sources: ["color/spectra.cpp", "fields/lowering.cpp", "fields/ornament.cpp", "fields/paths.cpp"]),
    layout(
        "SimulationLayout", "libs/cpp/graphics/simulation", ["EffectsLayout", "SchedulingLayout", "ShadingLayout"],
        exclude: [
            "cells.metal", "fluids", "growth/reaction.metal", "growth/reaction.mm", "library.mm", "particles/forces.json", "particles/look.json", "particles/neighbors.metal",
            "particles/sources.json", "particles/system.metal", "particles/system.mm", "potentials", "water/ocean.metal", "water/ocean.mm", "waves.metal", "waves.mm", "world.mm"
        ],
        sources: ["followed_rows.cpp", "growth/reaction.cpp", "particles/look.cpp", "particles/neighbors.cpp", "particles/solver.cpp", "water/ocean.cpp", "waves.cpp"]),
    layout(
        "VectorLayout", "libs/cpp/graphics/vector", ["SchedulingLayout", "ShadingLayout"],
        exclude: [
            "chains.metal", "compositing.metal", "contours.metal", "glyphs.metal", "hands.json", "media.json", "media.metal", "nearest.metal", "paints.metal", "picture.mm", "ribbons.metal",
            "tiles.metal"
        ],
        sources: ["areas.cpp", "contours.cpp", "drawings.cpp", "fitting.cpp", "glyphs.cpp", "paths.cpp", "windows.cpp"]),
    layout(
        "ViewportLayout", "libs/cpp/graphics/viewport", ["ImagingLayout", "SchedulingLayout", "ShadingLayout", "VectorLayout"],
        exclude: ["lines.metal", "marks.metal", "measures.metal", "model.metal", "terrain.metal", "textures.metal", "tones.metal", "visibility.metal"],
        sources: ["lines.cpp", "model.cpp", "surfaces.cpp", "terrain.cpp"])
]

let plugins: [Target] = [
    .plugin(name: "InterfaceDigestPlugin", capability: .buildTool(), path: "libs/swift/system/InterfaceDigestPlugin"),
    .plugin(name: "MetalShaderPlugin", capability: .buildTool(), dependencies: [dependency("MetalCompiler")], path: "libs/swift/graphics/MetalShaderPlugin"),
    .plugin(name: "PresetsPlugin", capability: .buildTool(), path: "libs/swift/graphics/PresetsPlugin")
]

let testSupport = library("TestSupport", "tests/support/swift/TestSupport", ["Concurrency", "Fixtures", "Files", "MemberwiseInit"], swift: suiteSwiftSettings + [softDeprecations])

let internalTargets: [Target] = [

    // --- [BUILD_TOOLS]

    .macro(
        name: "EncodingMacros", dependencies: ["SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftIfConfig", "SwiftParser", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacros"].map(dependency),
        path: "libs/swift/serialization/EncodingMacros", swiftSettings: swiftSettings, linkerSettings: linkerSettings),
    .executableTarget(
        name: "MetalCompiler", dependencies: ["Concurrency", "Encoding", "Files", "Subprocess"].map(dependency), path: "libs/swift/graphics/MetalCompiler", swiftSettings: swiftSettings,
        linkerSettings: linkerSettings),

    // --- [NATIVE]

    .systemLibrary(name: "CDarwin", path: "libs/swift/system/CDarwin"),
    .target(
        name: "MacOSSPI", path: "libs/swift/macos/MacOSSPI", cSettings: cSettings, cxxSettings: cxxSettings,
        linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("CoreServices"), .linkedFramework("IOKit"), .linkedFramework("QuartzCore"),
            .linkedFramework("CoreGraphics"),
            .unsafeFlags(
                ["-Xlinker", "-F/System/Library/PrivateFrameworks"]
                    + ["SkyLight", "TCC", "MultitouchSupport", "WindowManagement", "DisplayServices", "CoreBrightness"].flatMap { ["-Xlinker", "-weak_framework", "-Xlinker", $0] })
        ]), .systemLibrary(name: "OverlayLayout", path: "libs/swift/macos/OverlayLayout"),

    // --- [TEST_SUPPORT]

    testSupport
]

let package = Package(
    name: "Rasm", defaultLocalization: "en", platforms: [.macOS(.v27)],
    products: (exported.map(\.target) + layouts).map { .library(name: $0.name, targets: [$0.name]) } + plugins.map { .plugin(name: $0.name, targets: [$0.name]) },
    dependencies: catalog.map(\.dependency),
    targets: exported.map(\.target) + layouts + plugins + internalTargets + suites(of: testSupport, at: "tests/support/swift/TestSupportTests", Suite([], metal: []))
        + exported.flatMap { module in module.suite.map { suites(of: module.target, $0) } ?? [] }, cLanguageStandard: .c2x, cxxLanguageStandard: .cxx2b)
