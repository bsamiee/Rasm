// swift-tools-version: 6.4;(experimentalCGen)
import CompilerPluginSupport
import Foundation
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let cDialect = "-std=c2y"
let nativeRoot = "libs/cpp"
let nativeDirectory = URL(filePath: Context.packageDirectory, directoryHint: .isDirectory).appending(path: nativeRoot, directoryHint: .isDirectory)
let nativeInclude = "-I\(nativeDirectory.path(percentEncoded: false))"
let disabledClangWarnings = [
    "align-mismatch", "c++98-compat-pedantic", "c23-extensions", "lifetime-safety-lifetimebound-violation", "missing-designated-field-initializers", "missing-include-dirs",
    "objc-missing-property-synthesis", "padded", "pre-c11-compat", "pre-c23-compat", "selector-type-mismatch", "shadow-header", "switch-default", "thread-safety-negative", "undefined-func-template"
]
let cSettings: [CSetting] =
    [.unsafeFlags([cDialect]), .treatAllWarnings(as: .error), .enableWarning("everything")] + (disabledClangWarnings + ["c99-extensions", "declaration-after-statement"]).map { .disableWarning($0) }
let cxxSettings: [CXXSetting] = [.unsafeFlags(["-std=c++2d", "-fobjc-arc"]), .treatAllWarnings(as: .error), .enableWarning("everything")] + disabledClangWarnings.map { .disableWarning($0) }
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
    let dependencies: [String]?
    let metal: [String]?
    let resources: [Resource]

    init(_ dependencies: [String]? = nil, metal: [String]? = nil, resources: [Resource] = []) { (self.dependencies, self.metal, self.resources) = (dependencies, metal, resources) }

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

func layouts() throws -> [Target] {
    let files = try FileManager.default.subpathsOfDirectory(atPath: nativeDirectory.path(percentEncoded: false)).sorted()
    let suffix = "/module.modulemap"
    return try files.filter { $0.hasSuffix(suffix) }.map { map in
        let folder = String(map.dropLast(suffix.count))
        let path = "\(nativeRoot)/\(folder)"
        let declarations = try String(contentsOf: nativeDirectory.appending(path: map), encoding: .utf8)
        let name =
            switch declarations.firstMatch(of: /\bmodule\s+(\w+)/) {
            case .some(let module): String(module.output.1)
            case nil: fatalError("Missing module in \(map)")
            }
        let members = files.filter { $0.hasPrefix("\(folder)/") }.map { String($0.dropFirst(folder.count + 1)) }
        let frameworks = declarations.matches(of: /\blink\s+framework\s+"([^"]+)"/).map { LinkerSetting.linkedFramework(String($0.output.1)) }
        let excluded = members.filter { $0.hasPrefix("processor/") || $0.contains(/\.(?:cmake|in|jq|json|metal|sh|txt)$/) || ($0.hasSuffix(".mm") && frameworks.isEmpty) }
        let sources = Set(members).subtracting(excluded).filter { $0.contains(/\.(?:c|cpp|m|mm)$/) }
        let dependencies = declarations.matches(of: /\buse\s+(\w+)/).map { Target.Dependency.target(name: String($0.output.1)) }
        let settings = sources.contains { $0.contains(/\.[cm]$/) } ? cSettings + [.unsafeFlags([nativeInclude, "-fobjc-arc"])] : nil
        return sources.isEmpty || ["MaterialsLayout", "Meshes"].contains(name)
            ? .systemLibrary(name: name, path: path)
            : .target(
                name: name, dependencies: dependencies, path: path, exclude: excluded, publicHeadersPath: ".", cSettings: settings, cxxSettings: layoutSettings, linkerSettings: frameworks,
                plugins: ["PresetsPlugin"])
    }
}

func suites(of subject: Target, at folder: String? = nil, _ suite: Suite) -> [Target] {
    let path = folder ?? subject.path.map { "tests/\($0)" }
    func target(_ name: String, at path: String?, _ dependencies: [String], exclude: [String] = [], resources: [Resource] = [], linker: [LinkerSetting] = []) -> Target {
        .testTarget(
            name: name, dependencies: ([subject.name] + suiteDependencies.filter { $0 != subject.name } + dependencies).map(dependency), path: path, exclude: exclude, resources: resources,
            swiftSettings: suiteSwiftSettings + (resources.isEmpty ? [softDeprecations] : []), linkerSettings: linkerSettings + linker)
    }
    return [
        suite.dependencies.map { target("\(subject.name)Tests", at: path, $0, exclude: suite.metal.map { _ in ["Metal"] } ?? [], resources: suite.resources) },
        suite.metal.map { target("\(subject.name)MetalTests", at: path.map { "\($0)/Metal" }, $0, linker: [.linkedFramework("Metal")]) }
    ].compactMap(\.self)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let exported: [(target: Target, suite: Suite?)] = [

    // --- [APPLICATIONS]

    (library("Atelier", "products/apps/adobe/atelier", ["Applications", "Automation"], exclude: ["Info.plist", "icons", "server"], packageAccess: false), nil),
    (library("Rasad", "products/macos/rasad", ["Automation"], exclude: ["icons", "server"], packageAccess: false), nil),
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
            [
                "Color", "Concurrency", "Containers", "Encoding", "Host", "ImagingLayout", "ParametersLayout", "ReconstructionLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "Algorithms",
                "AsyncAlgorithms", "MemberwiseInit", "OrderedCollections"
            ], swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin", "PresetsPlugin"]),
        Suite(["Host", "Rendering", "PropertyBased"], metal: ["ImagingLayout", "ParametersLayout", "ReconstructionLayout", "Rendering", "ShadingLayout"])
    ),
    (
        library(
            "Materials", "libs/swift/graphics/Materials",
            [
                "Concurrency", "Denoising", "Encoding", "Imaging", "ImagingLayout", "MaterialsLayout", "Meshes", "ParametersLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "VectorLayout",
                "Algorithms", "AsyncAlgorithms", "MemberwiseInit", "OrderedCollections"
            ], plugins: ["InterfaceDigestPlugin"]), nil
    ),
    (
        library(
            "Rendering", "libs/swift/graphics/Rendering",
            [
                "Concurrency", "Containers", "Denoising", "Encoding", "ParametersLayout", "SchedulingLayout", "ShadingLayout", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore",
                "DequeModule", "HashTreeCollections", "MemberwiseInit", "OrderedCollections", "Tagged"
            ], exclude: ["Metal"], swift: resourceSwiftSettings, plugins: ["InterfaceDigestPlugin", "MetalShaderPlugin", "PresetsPlugin"]),
        Suite(["Concurrency", "ShadingLayout", "Tagged"], metal: ["Concurrency", "Imaging", "SchedulingLayout", "ShadingLayout", "AsyncAlgorithms"])
    ),
    (
        library(
            "Vector", "libs/swift/graphics/Vector",
            ["Concurrency", "Imaging", "ImagingLayout", "ParametersLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "VectorLayout", "Algorithms", "MemberwiseInit"],
            swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin", "PresetsPlugin"]), Suite(["Rendering"], metal: ["Rendering", "VectorLayout"])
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
                "AccessibilityControl", "Applications", "Color", "Concurrency", "Containers", "Desktop", "Effects", "EffectsLayout", "Encoding", "Files", "Host", "Imaging", "Interface", "JSONRPC",
                "Keyboard", "ParametersLayout", "Pointer", "Privacy", "Processes", "Rendering", "Search", "ShadingLayout", "Trackpad", "WindowServer", "Algorithms", "AsyncAlgorithms",
                "CasePaths", "CasePathsCore", "Clocks", "IdentifiedCollections", "Logging", "MemberwiseInit", "OrderedCollections", "ServiceLifecycle", "Tagged"
            ], swift: resourceSwiftSettings),
        Suite(
            [
                "Concurrency", "Desktop", "Effects", "EffectsLayout", "Encoding", "Files", "Interface", "Keyboard", "Pointer", "Processes", "Rendering", "ShadingLayout", "Trackpad", "WindowServer",
                "AsyncAlgorithms", "CasePaths", "CasePathsCore", "IdentifiedCollections", "OrderedCollections", "PropertyBased", "Tagged"
            ], metal: ["Color", "Desktop", "Effects", "Interface", "Rendering", "WindowServer"])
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
            ]), ["Concurrency", "Encoding", "Files", "AsyncAlgorithms", "CasePathsCore", "NIOCore", "NIOPosix", "NIOTestUtils", "Subprocess"]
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

    (library("Concurrency", "libs/swift/system/Concurrency", ["MemberwiseInit", "OrderedCollections"]), ["AsyncAlgorithms", "MemberwiseInit"]),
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
            linker: [.linkedLibrary("bsm")]), ["Concurrency", "Encoding", "Files", "CasePathsCore", "Subprocess"]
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
                "Color", "ColorUI", "Concurrency", "Desktop", "Effects", "Imaging", "Interface", "Pointer", "Rendering", "ShadingLayout", "Vector", "VectorLayout", "Algorithms", "CasePaths",
                "HeapModule", "MemberwiseInit", "OrderedCollections", "Tagged"
            ], swift: resourceSwiftSettings), Suite(["Effects", "Interface", "Pointer", "Algorithms", "OrderedCollections"], metal: [])
    ), (library("ColorUI", "libs/swift/ui/Color", ["Color"]), nil),
    (
        library(
            "Effects", "libs/swift/ui/Effects",
            [
                "ChartsLayout", "Color", "ColorUI", "Concurrency", "Containers", "EffectsLayout", "Encoding", "Host", "Imaging", "ImagingLayout", "Interface", "ParametersLayout",
                "ReconstructionLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "SimulationLayout", "Vector", "VectorLayout", "ViewportLayout", "Algorithms", "AsyncAlgorithms", "CasePaths",
                "CasePathsCore", "ConcurrencyExtras", "MemberwiseInit"
            ], exclude: ["Metal"], swift: resourceSwiftSettings, plugins: ["MetalShaderPlugin", "PresetsPlugin"]),
        Suite(
            ["Color", "EffectsLayout", "Imaging", "ImagingLayout", "Interface", "Rendering", "ShadingLayout", "SimulationLayout", "Tagged"],
            metal: ["Color", "Concurrency", "EffectsLayout", "Imaging", "ImagingLayout", "Rendering", "ShadingLayout", "SimulationLayout", "Vector", "VectorLayout"])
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
            "MaterialsUI", "libs/swift/ui/Materials", ["Color", "Effects", "Imaging", "ImagingLayout", "Interface", "Materials", "MaterialsLayout", "Rendering", "ShadingLayout", "OrderedCollections"],
            swift: resourceSwiftSettings), nil
    ),
    (
        library(
            "Viewport", "libs/swift/ui/Viewport",
            [
                "Effects", "EffectsLayout", "Imaging", "ParametersLayout", "ReconstructionLayout", "Rendering", "ShadingLayout", "Vector", "VectorLayout", "ViewportLayout", "Algorithms",
                "MemberwiseInit"
            ]), nil
    )
]

let nativeTargets = try layouts()
let nativeHeaders = Target.target(
    name: "NativeHeaders", path: "libs/swift/graphics/NativeHeaders",
    exclude: Set(nativeTargets.compactMap(\.path).map { $0.dropFirst(nativeRoot.count + 1).prefix { $0 != "/" } }).sorted().map { "include/\($0)" },
    cSettings: [.unsafeFlags([cDialect])])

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
        name: "MacOSSPI", path: "libs/swift/macos/MacOSSPI", cSettings: cSettings, cxxSettings: cxxSettings + [.unsafeFlags(["-fno-cxx-modules"])],
        linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("CoreFoundation"), .linkedFramework("CoreGraphics"), .linkedFramework("CoreServices"),
            .linkedFramework("Foundation"), .linkedFramework("IOKit"), .linkedFramework("QuartzCore"),
            .unsafeFlags(
                ["-Xlinker", "-F/System/Library/PrivateFrameworks"]
                    + ["SkyLight", "TCC", "MultitouchSupport", "WindowManagement", "DisplayServices", "CoreBrightness"].flatMap { ["-Xlinker", "-weak_framework", "-Xlinker", $0] })
        ]),

    // --- [TEST_SUPPORT]

    testSupport
]

let package = Package(
    name: "Rasm", defaultLocalization: "en", platforms: [.macOS(.v27)],
    products: (exported.map(\.target) + nativeTargets).map { .library(name: $0.name, targets: [$0.name] + ($0.type == .system ? [] : [nativeHeaders.name])) }
        + plugins.map { .plugin(name: $0.name, targets: [$0.name]) }, dependencies: catalog.map(\.dependency),
    targets: exported.map(\.target) + nativeTargets + [nativeHeaders] + plugins + internalTargets + suites(of: testSupport, at: "tests/support/swift/TestSupportTests", Suite([], metal: []))
        + exported.flatMap { module in module.suite.map { suites(of: module.target, $0) } ?? [] })
