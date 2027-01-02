// swift-tools-version: 6.4;(experimentalCGen)
import CompilerPluginSupport
import Foundation
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let cDialect = "-std=c2y"
let nativeRoot = "libs/cpp"
let root = URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)
let nativeDirectory = root.appending(path: nativeRoot, directoryHint: .isDirectory)
let nativeInclude = "-I\(nativeDirectory.path(percentEncoded: false))"
let disabledClangWarnings = [
    "align-mismatch", "c++98-compat-pedantic", "c23-extensions", "lifetime-safety-lifetimebound-violation", "missing-designated-field-initializers", "missing-include-dirs",
    "objc-missing-property-synthesis", "padded", "pre-c11-compat", "pre-c23-compat", "selector-type-mismatch", "shadow-header", "switch-default", "thread-safety-negative", "undefined-func-template"
]
let cSettings: [CSetting] =
    [.unsafeFlags([cDialect, "-ferror-limit=0"]), .treatAllWarnings(as: .error), .enableWarning("everything")]
    + (disabledClangWarnings + ["c99-extensions", "declaration-after-statement"]).map { .disableWarning($0) }
let cxxSettings: [CXXSetting] =
    [.unsafeFlags(["-std=c++2d", "-fobjc-arc", "-ferror-limit=0"]), .treatAllWarnings(as: .error), .enableWarning("everything")] + disabledClangWarnings.map { .disableWarning($0) }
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
let librarySwiftSettings = languageSwiftSettings + [expressionScopes(1_000), .treatWarning("UntypedThrows", as: .error)]
let suiteSwiftSettings = languageSwiftSettings + [expressionScopes(10_000)]
let swiftSettings = librarySwiftSettings + [softDeprecations]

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
        [
            "SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftIfConfig", "SwiftParser", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacroExpansion", "SwiftSyntaxMacros",
            "SwiftSyntaxMacrosGenericTestSupport", "SwiftSyntaxMacrosTestSupport"
        ]
    ),

    // --- [CONFIGURATION]

    (.package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"), ["ArgumentParser"]),
    (.package(url: "https://github.com/apple/swift-configuration", from: "1.6.0", traits: [.defaults, "PropertyList", "Reloading"]), ["Configuration"]),

    // --- [DISTRIBUTION]

    (.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.2"), ["Sparkle"]),

    // --- [LANGUAGE]

    (.package(url: "https://github.com/apple/swift-atomics", from: "1.3.1"), ["Atomics"]),
    (.package(url: "https://github.com/pointfreeco/swift-case-paths", from: "1.11.1"), ["CasePaths", "CasePathsCore"]),
    (.package(url: "https://github.com/pointfreeco/swift-concurrency-extras", from: "1.4.3"), ["ConcurrencyExtras"]),
    (.package(url: "https://github.com/gohanlon/swift-memberwise-init-macro", from: "1.0.0"), ["MemberwiseInit"]),
    (.package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0"), ["Tagged"]),

    // --- [NETWORK]

    (.package(url: "https://github.com/apple/swift-nio", from: "2.106.1"), ["NIOCore", "NIOFoundationEssentialsCompat", "NIOHTTP1", "NIOPosix", "NIOTestUtils"]),

    // --- [OBSERVABILITY]

    (.package(url: "https://github.com/apple/swift-distributed-tracing", from: "1.8.0"), ["InMemoryTracing", "Instrumentation", "Tracing"]),
    (.package(url: "https://github.com/apple/swift-log", from: "1.18.0"), ["InMemoryLogging", "Logging"]),
    (.package(url: "https://github.com/apple/swift-metrics", from: "2.13.1"), ["CoreMetrics", "Metrics", "MetricsTestKit"]),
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
let products = Dictionary(
    uniqueKeysWithValues: catalog.flatMap { dependency, products in
        let package =
            switch dependency.kind {
            case .sourceControl(let name, let location, _), .fileSystem(let name, let location): name ?? URL(filePath: location).lastPathComponent.replacing(/\.git$/, with: "")
            case .registry(let id, _): id
            @unknown default: fatalError("Package.Dependency.Kind \(dependency.kind) states no package identity")
            }
        return products.map { ($0, Target.Dependency.product(name: $0, package: package)) }
    })

// --- [TYPES] ---------------------------------------------------------------------------

struct Suite: ExpressibleByArrayLiteral {
    let dependencies: [String]?
    let metal: [String]?
    let resources: [Resource]

    init(_ dependencies: [String]? = nil, metal: [String]? = nil, resources: [Resource] = []) { (self.dependencies, self.metal, self.resources) = (dependencies, metal, resources) }

    init(arrayLiteral elements: String...) { self.init(elements) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func expressionScopes(_ limit: Int) -> SwiftSetting { .unsafeFlags(["-warn-long-expression-type-checking-scopes", "\(limit)"].flatMap { ["-Xfrontend", $0] }) }

func dependency(_ name: String) -> Target.Dependency { products[name] ?? .target(name: name) }

func buildTool(_ path: String, using dependencies: [Target.Dependency] = []) -> Target {
    .plugin(name: URL(filePath: path).lastPathComponent, capability: .buildTool(), dependencies: dependencies, path: path)
}

@MainActor func library(
    _ path: String, name: String? = nil, _ dependencies: [String], exclude: [String] = [], resources: [Resource] = [], swift: [SwiftSetting] = librarySwiftSettings, linker: [LinkerSetting]? = nil,
    presets: [String] = [], interfaces: [String] = [], shaders: Bool = false
) throws -> Target {
    let directory = root.appending(path: path, directoryHint: .isDirectory)
    let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    let accessor = shaders || !resources.isEmpty || contents.contains { ["xcassets", "xcstrings"].contains($0.pathExtension) && !exclude.contains($0.lastPathComponent) }
    let metal = shaders ? contents.map(\.lastPathComponent).filter { $0 == "Metal" } : []
    let packageAccess = !path.hasPrefix("products/")
    let generators = [
        (interfaceDigest.name, interfaces.map { "INTERFACE_DIGEST_\($0)" }), (metalShader.name, shaders ? ["METAL_SHADER_LIBRARY"] : []),
        (presetsPlugin.name, presets.map { "PRESETS_\($0)" } + (packageAccess && !presets.isEmpty ? ["PACKAGE_RECORDS"] : []))
    ].filter { !$0.1.isEmpty }
    let conditions = generators.flatMap(\.1).map { SwiftSetting.define($0) }
    return .target(
        name: name ?? directory.lastPathComponent, dependencies: (Set(presets + interfaces).sorted() + dependencies).map(dependency), path: path, exclude: exclude + metal, resources: resources,
        packageAccess: packageAccess, swiftSettings: swift + conditions + (accessor ? [] : [softDeprecations]), linkerSettings: linker, plugins: generators.map { .plugin(name: $0.0) })
}

@MainActor func layouts(importing external: Set<String>) throws -> [Target] {
    let files = try FileManager.default.subpathsOfDirectory(atPath: nativeDirectory.path(percentEncoded: false)).sorted()
    let suffix = "/module.modulemap"
    return try files.filter { $0.hasSuffix(suffix) }.map { map in
        let folder = String(map.dropLast(suffix.count))
        let path = "\(nativeRoot)/\(folder)"
        let declarations = try String(contentsOf: nativeDirectory.appending(path: map), encoding: .utf8)
        let name =
            switch declarations.firstMatch(of: /\bmodule\s+(\w+)/) {
            case let module?: String(module.1)
            case nil: fatalError("Missing module in \(map)")
            }
        let prefix = "\(folder)/"
        let members = files.filter { $0.hasPrefix(prefix) && !$0.hasPrefix("\(prefix)processor/") }.map { String($0.dropFirst(prefix.count)) }
        let frameworks = declarations.matches(of: /\blink\s+framework\s+"([^"]+)"/).map { LinkerSetting.linkedFramework(String($0.output.1)) }
        let excluded = members.filter { $0 == "processor" || $0.contains(/\.(?:cmake|in|jq|json|metal|sh|txt)$/) || ($0.hasSuffix(".mm") && frameworks.isEmpty) }
        let sources = Set(members).subtracting(excluded)
        let c = sources.contains { $0.contains(/\.[cm]$/) }
        let cxx = sources.contains { $0.contains(/\.(?:cc|cpp|cxx|mm)$/) }
        let dependencies = declarations.matches(of: /\buse\s+(\w+)/).map { Target.Dependency.target(name: String($0.output.1)) }
        return !(c || cxx) || external.contains(name)
            ? .systemLibrary(name: name, path: path)
            : .target(
                name: name, dependencies: dependencies, path: path, exclude: excluded, publicHeadersPath: ".", cSettings: c ? cSettings + [.unsafeFlags([nativeInclude, "-fobjc-arc"])] : nil,
                cxxSettings: layoutSettings, linkerSettings: cxx ? frameworks : frameworks + [.linkedLibrary("c++")], plugins: [.plugin(name: presetsPlugin.name)])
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

let metalCompiler = Target.executableTarget(
    name: "MetalCompiler", dependencies: ["Concurrency", "Encoding", "Files", "Subprocess"].map(dependency), path: "libs/swift/graphics/MetalCompiler", swiftSettings: swiftSettings,
    linkerSettings: linkerSettings)
let interfaceDigest = buildTool("libs/swift/system/InterfaceDigestPlugin")
let metalShader = buildTool("libs/swift/graphics/MetalShaderPlugin", using: [.target(name: metalCompiler.name)])
let presetsPlugin = buildTool("libs/swift/graphics/PresetsPlugin")
let plugins = [interfaceDigest, metalShader, presetsPlugin]

let exported: [(target: Target, suite: Suite?)] = try [

    // --- [APPLICATIONS]

    (library("products/apps/adobe/atelier", name: "Atelier", ["Applications", "Automation"], exclude: ["Info.plist", "icons", "plugins", "server"]), nil),
    (
        library(
            "products/macos/hamvar", name: "Hamvar",
            [
                "AccessibilityControl", "Applications", "Automation", "CDarwin", "Canvas", "Color", "Concurrency", "Containers", "Desktop", "Disks", "Encoding", "Files", "HIDDevices", "HamvarCommand",
                "HamvarIntents", "Host", "Hosting", "Imaging", "InputMapping", "Interface", "JSONRPC", "Keyboard", "NowPlaying", "Pointer", "Privacy", "PrivacyUI", "Processes", "Search", "Trackpad",
                "WindowControl", "WindowServer", "Algorithms", "AsyncAlgorithms", "Atomics", "CasePaths", "CasePathsCore", "Configuration", "DequeModule", "IdentifiedCollections", "Logging",
                "NIOCore", "NIOHTTP1", "NIOPosix", "OrderedCollections", "ServiceLifecycle", "Sparkle", "Subprocess", "Tagged"
            ], exclude: ["Command", "Hamvar.entitlements", "Hamvar.sdef", "HamvarMain.swift", "Info.plist", "Intents", "Localizable.xcstrings", "Service", "Widget", "icons"],
            swift: librarySwiftSettings + [.defaultIsolation(MainActor.self)]), nil
    ),
    (
        library(
            "products/macos/hamvar/Command", name: "HamvarCommand",
            ["Applications", "Automation", "Concurrency", "Encoding", "Files", "Host", "Hosting", "InputMapping", "JSONRPC", "Keyboard", "Pointer", "Algorithms", "ArgumentParser", "MemberwiseInit"],
            exclude: ["HamvarCommandMain.swift"]), nil
    ), (library("products/macos/hamvar/Intents", name: "HamvarIntents", ["Encoding", "Files", "HIDDevices", "Host", "NowPlaying", "MemberwiseInit"]), nil),
    (
        library(
            "products/macos/hamvar/Service", name: "HamvarService", ["Applications", "Encoding", "Files", "InputMapping", "Logging", "ServiceLifecycle", "UnixSignals"],
            exclude: ["HamvarServiceMain.swift", "HamvarService.entitlements", "Info.plist", "app.rasm.hamvar.service.plist"]), nil
    ),
    (
        library(
            "products/macos/hamvar/Widget", name: "HamvarWidget", ["Color", "HamvarIntents", "Host", "Algorithms", "Logging"],
            exclude: ["HamvarWidgetMain.swift", "HamvarWidget.entitlements", "Info.plist"]), nil
    ), (library("products/macos/rasad", name: "Rasad", ["Automation"], exclude: ["icons", "server"]), nil),
    (
        library(
            "products/macos/relay", name: "Relay",
            [
                "Applications", "Color", "Concurrency", "Encoding", "Files", "Host", "Hosting", "Interface", "JSONRPC", "Privacy", "PrivacyUI", "Processes", "RelayWidget", "Algorithms",
                "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Configuration", "DequeModule", "IdentifiedCollections", "Instrumentation", "Logging", "MemberwiseInit", "OrderedCollections",
                "ServiceLifecycle", "Sparkle", "Subprocess", "Tracing"
            ], exclude: ["AGENTS.md", "CLAUDE.md", "icons", "Relay.entitlements", "RelayMain.swift", "Widget"], swift: librarySwiftSettings + [.defaultIsolation(MainActor.self)]),
        [
            "Concurrency", "Encoding", "Files", "Hosting", "Interface", "JSONRPC", "Privacy", "Processes", "RelayWidget", "AsyncAlgorithms", "CasePathsCore", "IdentifiedCollections",
            "InMemoryTracing", "OrderedCollections", "Subprocess", "Tracing"
        ]
    ), (library("products/macos/relay/Widget", name: "RelayWidget", ["ColorUI", "Files", "MemberwiseInit"], exclude: ["Info.plist", "RelayWidgetMain.swift"]), nil),

    // --- [DATA]

    (library("libs/swift/data/Containers", ["Encoding", "Algorithms", "CasePaths", "IdentifiedCollections", "OrderedCollections"]), ["CasePathsCore", "PropertyBased"]),

    // --- [GRAPHICS]

    (
        library("libs/swift/graphics/Color", ["Encoding", "Algorithms", "CasePaths", "IdentifiedCollections", "MemberwiseInit", "OrderedCollections"]),
        ["Algorithms", "IdentifiedCollections", "OrderedCollections"]
    ),
    (
        library(
            "libs/swift/graphics/Imaging",
            [
                "Color", "Concurrency", "Containers", "Encoding", "Files", "Host", "ParametersLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "Algorithms", "AsyncAlgorithms", "DequeModule",
                "MemberwiseInit", "OrderedCollections"
            ], presets: ["ImagingLayout", "ReconstructionLayout"], shaders: true),
        Suite(
            ["Concurrency", "Host", "ImagingLayout", "ParametersLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "PropertyBased"],
            metal: ["Containers", "Host", "ImagingLayout", "ParametersLayout", "ReconstructionLayout", "Rendering", "ShadingLayout"])
    ),
    (
        library(
            "libs/swift/graphics/Materials",
            [
                "Concurrency", "Denoising", "Encoding", "Files", "Imaging", "ImagingLayout", "Meshes", "ParametersLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "VectorLayout",
                "ViewportLayout", "Algorithms", "AsyncAlgorithms", "MemberwiseInit", "OrderedCollections"
            ], presets: ["MaterialsLayout"], interfaces: ["MaterialsLayout"]),
        Suite(["MaterialsLayout", "Rendering"], metal: ["Encoding", "Interface", "MaterialsLayout", "MaterialsUI", "Rendering", "ShadingLayout", "CasePathsCore", "OrderedCollections"])
    ),
    (
        library(
            "libs/swift/graphics/Rendering",
            [
                "Concurrency", "Containers", "Encoding", "Files", "Host", "ParametersLayout", "Algorithms", "CasePaths", "CasePathsCore", "DequeModule", "HashTreeCollections", "MemberwiseInit",
                "OrderedCollections", "Tagged"
            ], presets: ["SchedulingLayout", "ShadingLayout"], interfaces: ["Denoising"], shaders: true),
        Suite(
            ["Concurrency", "Denoising", "Encoding", "ParametersLayout", "SchedulingLayout", "ShadingLayout", "Tagged"],
            metal: ["Concurrency", "Denoising", "Imaging", "SchedulingLayout", "ShadingLayout", "AsyncAlgorithms"])
    ),
    (
        library(
            "libs/swift/graphics/Vector",
            [
                "Concurrency", "Containers", "Encoding", "Imaging", "ImagingLayout", "ParametersLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "Algorithms", "MemberwiseInit",
                "OrderedCollections"
            ], presets: ["VectorLayout"], shaders: true), Suite(["Rendering", "VectorLayout"], metal: ["Rendering", "VectorLayout"])
    ),

    // --- [HID]

    (
        library(
            "libs/swift/hid/InputMapping",
            [
                "CDarwin", "Concurrency", "Encoding", "Files", "HIDDevices", "Host", "Keyboard", "ParametersLayout", "Pointer", "Algorithms", "AsyncAlgorithms", "CasePaths", "DequeModule", "Logging",
                "MemberwiseInit", "OrderedCollections", "Tagged"
            ], interfaces: ["Expressions"]), ["HIDDevices", "Keyboard", "Pointer"]
    ),
    (
        library("libs/swift/hid/HIDDevices", ["Concurrency", "Encoding", "Host", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "DequeModule", "MemberwiseInit", "Tagged"]),
        ["Concurrency", "Encoding", "Host", "AsyncAlgorithms", "CasePathsCore", "Tagged"]
    ),
    (
        library(
            "libs/swift/hid/Keyboard", ["Concurrency", "Encoding", "HIDDevices", "Host", "Algorithms", "AsyncAlgorithms", "CasePaths", "DequeModule", "MemberwiseInit", "OrderedCollections", "Tagged"]),
        ["Encoding", "HIDDevices", "Algorithms", "AsyncAlgorithms", "CasePathsCore", "Tagged"]
    ),
    (
        library(
            "libs/swift/hid/Pointer",
            ["CDarwin", "Concurrency", "Encoding", "HIDDevices", "Host", "MacOSSPI", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "DequeModule", "MemberwiseInit", "Tagged"]),
        ["Encoding", "HIDDevices", "Tagged"]
    ),
    (library("libs/swift/hid/Trackpad", ["Concurrency", "Encoding", "HIDDevices", "Host", "MacOSSPI", "Pointer", "Algorithms", "CasePaths", "MemberwiseInit"]), ["Concurrency", "MacOSSPI", "Pointer"]),

    // --- [MACOS]

    (
        library(
            "libs/swift/macos/AccessibilityControl",
            ["Concurrency", "Containers", "Desktop", "Encoding", "MacOSSPI", "Privacy", "Processes", "Algorithms", "CasePaths", "CasePathsCore", "DequeModule", "MemberwiseInit", "OrderedCollections"]),
        ["Concurrency", "Processes", "AsyncAlgorithms", "PropertyBased"]
    ),
    (
        library(
            "libs/swift/macos/Applications",
            [
                "AccessibilityControl", "CDarwin", "Concurrency", "Containers", "Encoding", "Files", "Privacy", "Processes", "Search", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore",
                "Logging", "MemberwiseInit", "OrderedCollections", "Subprocess"
            ]), ["Concurrency", "Encoding", "Files", "Privacy", "Processes", "Search", "CasePathsCore", "PropertyBased"]
    ),
    (
        library(
            "libs/swift/macos/Automation",
            [
                "AccessibilityControl", "Applications", "Concurrency", "Containers", "Desktop", "Encoding", "Files", "HIDDevices", "Host", "Hosting", "Imaging", "Interface", "JSONRPC", "Keyboard",
                "MacOSSPI", "Pointer", "Privacy", "Processes", "Rendering", "Search", "WindowServer", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "IdentifiedCollections", "Logging",
                "MemberwiseInit", "OrderedCollections", "ServiceLifecycle", "Subprocess", "Tagged", "VisionRecognition"
            ]),
        Suite(
            [
                "AccessibilityControl", "Applications", "Concurrency", "Desktop", "Encoding", "Files", "Interface", "JSONRPC", "Keyboard", "MacOSSPI", "Pointer", "Privacy", "Processes", "Search",
                "WindowServer", "AsyncAlgorithms", "CasePathsCore", "Clocks", "IdentifiedCollections", "OrderedCollections", "PropertyBased", "Subprocess", "Tagged"
            ], resources: [.copy("server-messages.json")])
    ),
    (
        library(
            "libs/swift/macos/Desktop",
            ["Concurrency", "Encoding", "Host", "MacOSSPI", "Algorithms", "AsyncAlgorithms", "CasePaths", "DequeModule", "IdentifiedCollections", "MemberwiseInit", "OrderedCollections", "Tagged"]),
        ["Interface", "AsyncAlgorithms", "IdentifiedCollections", "PropertyBased", "Tagged"]
    ),
    (
        library(
            "libs/swift/macos/Hosting",
            [
                "Applications", "CDarwin", "Concurrency", "Containers", "Encoding", "Files", "Host", "Privacy", "Processes", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore",
                "Configuration", "CoreMetrics", "Instrumentation", "Logging", "MemberwiseInit", "OTel", "OTelSemanticConventions", "ServiceLifecycle", "Sparkle", "Subprocess", "Tracing", "UnixSignals"
            ]),
        [
            "Concurrency", "Encoding", "Files", "Privacy", "Processes", "AsyncAlgorithms", "CasePathsCore", "Configuration", "CoreMetrics", "InMemoryLogging", "InMemoryTracing", "Instrumentation",
            "Logging", "MetricsTestKit", "OTel", "ServiceLifecycle", "Sparkle"
        ]
    ),
    (
        library(
            "libs/swift/macos/NowPlaying",
            ["Applications", "Concurrency", "Encoding", "Host", "Imaging", "Privacy", "Processes", "AsyncAlgorithms", "Logging", "MemberwiseInit", "OrderedCollections", "Subprocess"]),
        ["Concurrency", "Processes", "CasePathsCore", "Subprocess"]
    ), (library("libs/swift/macos/Privacy", ["Concurrency", "Encoding", "Processes", "Algorithms", "AsyncAlgorithms", "CasePaths", "MemberwiseInit"]), ["AsyncAlgorithms"]),
    (library("libs/swift/macos/VisionRecognition", ["Encoding", "Algorithms", "CasePaths", "MemberwiseInit"]), ["Encoding", "CasePathsCore"]),
    (
        library(
            "libs/swift/macos/WindowControl",
            [
                "AccessibilityControl", "Applications", "Color", "Concurrency", "Containers", "Desktop", "Effects", "EffectsLayout", "Encoding", "Files", "HIDDevices", "Host", "Imaging",
                "InputMapping", "Interface", "JSONRPC", "Keyboard", "MacOSSPI", "ParametersLayout", "Pointer", "Privacy", "Processes", "Rendering", "Search", "ShadingLayout", "Trackpad",
                "WindowServer", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "Clocks", "DequeModule", "IdentifiedCollections", "Logging", "MemberwiseInit", "OrderedCollections",
                "ServiceLifecycle", "Tagged"
            ]),
        Suite(
            [
                "Concurrency", "Containers", "Desktop", "Effects", "EffectsLayout", "Encoding", "Files", "HIDDevices", "InputMapping", "Interface", "Keyboard", "MacOSSPI", "Pointer", "Privacy",
                "Processes", "Rendering", "ShadingLayout", "Trackpad", "WindowServer", "AsyncAlgorithms", "CasePathsCore", "Clocks", "IdentifiedCollections", "OrderedCollections", "PropertyBased",
                "Tagged"
            ], metal: ["Color", "Containers", "Desktop", "Effects", "Imaging", "Interface", "Rendering", "WindowServer", "Tagged"])
    ),
    (
        library(
            "libs/swift/macos/WindowServer",
            [
                "AccessibilityControl", "Concurrency", "Containers", "Desktop", "Encoding", "Files", "Host", "Imaging", "Interface", "Keyboard", "MacOSSPI", "Privacy", "Processes", "Rendering",
                "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "DequeModule", "IdentifiedCollections", "MemberwiseInit", "OrderedCollections", "Tagged"
            ], linker: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("IOSurface")]),
        Suite(
            [
                "AccessibilityControl", "Concurrency", "Desktop", "Effects", "Encoding", "Interface", "MacOSSPI", "Privacy", "Processes", "AsyncAlgorithms", "CasePathsCore", "IdentifiedCollections",
                "Tagged"
            ], metal: ["Concurrency", "Encoding", "Imaging", "Processes", "Rendering"])
    ),

    // --- [NETWORK]

    (
        library(
            "libs/swift/network/JSONRPC",
            [
                "Concurrency", "Encoding", "Files", "Processes", "CasePaths", "Instrumentation", "MemberwiseInit", "Metrics", "NIOCore", "NIOFoundationEssentialsCompat", "NIOPosix",
                "OTelSemanticConventions", "ServiceLifecycle", "Subprocess", "Tracing"
            ]), ["Concurrency", "Encoding", "Files", "AsyncAlgorithms", "CasePathsCore", "NIOCore", "NIOPosix", "NIOTestUtils", "Subprocess"]
    ),

    // --- [SERIALIZATION]

    (
        library("libs/swift/serialization/Encoding", ["EncodingMacros", "Algorithms", "CasePaths", "MemberwiseInit"]),
        [
            "EncodingMacros", "CasePaths", "CasePathsCore", "PropertyBased", "SwiftDiagnostics", "SwiftIfConfig", "SwiftSyntax", "SwiftSyntaxMacroExpansion", "SwiftSyntaxMacrosGenericTestSupport",
            "SwiftSyntaxMacrosTestSupport"
        ]
    ),

    // --- [SYSTEM]

    (.systemLibrary(name: "CDarwin", path: "libs/swift/system/CDarwin"), nil), (library("libs/swift/system/Concurrency", ["AsyncAlgorithms", "DequeModule"]), ["AsyncAlgorithms", "MemberwiseInit"]),
    (library("libs/swift/system/Disks", ["CDarwin", "Concurrency", "Encoding", "Host", "Processes", "CasePaths", "IdentifiedCollections", "MemberwiseInit"]), ["CDarwin", "Concurrency", "Processes"]),
    (
        library(
            "libs/swift/system/Files", ["Concurrency", "Encoding", "Algorithms", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "MemberwiseInit"],
            swift: librarySwiftSettings + [.unsafeFlags(["-Xcc", "-D_DARWIN_UNLIMITED_SELECT"])]), ["Concurrency", "Encoding", "AsyncAlgorithms", "CasePathsCore"]
    ),
    (
        library("libs/swift/system/Host", ["CDarwin", "Concurrency", "Encoding", "Files", "MacOSSPI", "Processes", "AsyncAlgorithms", "CasePaths", "CasePathsCore", "MemberwiseInit"]),
        ["CDarwin", "Concurrency", "Encoding", "Processes", "AsyncAlgorithms", "CasePathsCore"]
    ),
    (
        library(
            "libs/swift/system/Processes", ["CDarwin", "Concurrency", "Encoding", "Files", "Algorithms", "AsyncAlgorithms", "CasePaths", "MemberwiseInit", "Subprocess"],
            linker: [.linkedLibrary("bsm")]), ["Concurrency", "Encoding", "Files", "AsyncAlgorithms", "CasePathsCore", "Subprocess"]
    ),

    // --- [TEST_SUPPORT]

    (library("tests/support/swift/Fixtures", ["Encoding", "MemberwiseInit"]), nil),

    // --- [TEXT]

    (library("libs/swift/text/Search", ["Encoding", "Algorithms", "CasePaths", "MemberwiseInit"]), ["Encoding", "PropertyBased"]),

    // --- [UI]

    (
        library(
            "libs/swift/ui/Canvas",
            [
                "Color", "ColorUI", "Concurrency", "Desktop", "Effects", "Encoding", "Imaging", "Interface", "Pointer", "Rendering", "Algorithms", "CasePaths", "HeapModule", "MemberwiseInit",
                "OrderedCollections", "Tagged"
            ]), Suite(["Effects", "Imaging", "Interface", "Pointer", "Rendering", "Algorithms", "CasePathsCore", "OrderedCollections"], metal: [])
    ), (library("libs/swift/ui/Color", name: "ColorUI", ["Color", "MacOSSPI"]), ["Color"]),
    (library("libs/swift/ui/Privacy", name: "PrivacyUI", ["Concurrency", "Host", "Interface", "Privacy", "Algorithms", "MemberwiseInit"]), ["Concurrency", "Interface", "Privacy"]),
    (
        library(
            "libs/swift/ui/Effects",
            [
                "Color", "ColorUI", "Concurrency", "Containers", "Desktop", "Encoding", "Host", "Imaging", "ImagingLayout", "Interface", "MacOSSPI", "ParametersLayout", "ReconstructionLayout",
                "Rendering", "SchedulingLayout", "ShadingLayout", "Vector", "VectorLayout", "Algorithms", "AsyncAlgorithms", "ConcurrencyExtras", "MemberwiseInit"
            ], presets: ["ChartsLayout", "EffectsLayout", "SimulationLayout", "ViewportLayout"], interfaces: ["SimulationLayout"], shaders: true),
        Suite(
            [
                "ChartsLayout", "Color", "Containers", "EffectsLayout", "Encoding", "Host", "Imaging", "ImagingLayout", "Interface", "ParametersLayout", "Rendering", "ShadingLayout",
                "SimulationLayout", "Tagged"
            ],
            metal: [
                "ChartsLayout", "Color", "Concurrency", "Containers", "EffectsLayout", "Imaging", "ImagingLayout", "Rendering", "SchedulingLayout", "ShadingLayout", "SimulationLayout", "Vector",
                "VectorLayout", "AsyncAlgorithms"
            ])
    ),
    (
        library(
            "libs/swift/ui/Interface",
            [
                "Applications", "Color", "ColorUI", "Concurrency", "Containers", "Desktop", "Encoding", "Files", "Keyboard", "Pointer", "Search", "Algorithms", "AsyncAlgorithms", "CasePaths",
                "CasePathsCore", "Clocks", "ConcurrencyExtras", "DequeModule", "HashTreeCollections", "IdentifiedCollections", "Logging", "MemberwiseInit", "OrderedCollections", "Tagged",
                "_RopeModule"
            ], resources: [.copy("Input/Editors/highlightjs")]),
        [
            "Color", "ColorUI", "Concurrency", "Desktop", "Encoding", "Files", "Keyboard", "Pointer", "Search", "Algorithms", "AsyncAlgorithms", "CasePathsCore", "Clocks", "IdentifiedCollections",
            "OrderedCollections", "PropertyBased", "Tagged"
        ]
    ),
    (
        library(
            "libs/swift/ui/Materials", name: "MaterialsUI",
            [
                "Canvas", "Color", "ColorUI", "Concurrency", "Effects", "Encoding", "Files", "Imaging", "ImagingLayout", "Interface", "Materials", "MaterialsLayout", "ParametersLayout", "Rendering",
                "ShadingLayout", "MemberwiseInit", "OrderedCollections"
            ]), ["Materials", "Rendering", "ShadingLayout"]
    ),
    (
        library(
            "libs/swift/ui/Viewport",
            [
                "Concurrency", "Containers", "Effects", "EffectsLayout", "Encoding", "Imaging", "ParametersLayout", "ReconstructionLayout", "Rendering", "ShadingLayout", "Vector", "VectorLayout",
                "ViewportLayout", "Algorithms", "MemberwiseInit"
            ]),
        Suite(
            ["Effects", "Rendering", "ShadingLayout", "ViewportLayout"],
            metal: ["Effects", "EffectsLayout", "Imaging", "ReconstructionLayout", "Rendering", "ShadingLayout", "Vector", "VectorLayout", "ViewportLayout"])
    )
]

let nativeTargets = try layouts(importing: ["Expressions", "MaterialsLayout", "Meshes"])
let nativeHeaders = Target.target(name: "NativeHeaders", path: "libs/swift/graphics/NativeHeaders", exclude: ["include"], cSettings: [.unsafeFlags([cDialect])])

let testSupport = try library("tests/support/swift/TestSupport", ["Concurrency", "Encoding", "Files", "Fixtures", "Host", "Processes", "MemberwiseInit", "Subprocess"], swift: suiteSwiftSettings)

let internalTargets: [Target] = [

    // --- [BUILD_TOOLS]

    .macro(
        name: "EncodingMacros", dependencies: ["SwiftCompilerPlugin", "SwiftDiagnostics", "SwiftIfConfig", "SwiftParser", "SwiftSyntax", "SwiftSyntaxBuilder", "SwiftSyntaxMacros"].map(dependency),
        path: "libs/swift/serialization/EncodingMacros", swiftSettings: swiftSettings, linkerSettings: linkerSettings), metalCompiler,

    // --- [NATIVE]

    .target(
        name: "MacOSSPI", path: "libs/swift/macos/MacOSSPI", cxxSettings: cxxSettings + [.unsafeFlags(["-fcxx-modules"])],
        linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"), .linkedFramework("CoreBluetooth"), .linkedFramework("CoreFoundation"), .linkedFramework("CoreGraphics"),
            .linkedFramework("CoreServices"), .linkedFramework("Foundation"), .linkedFramework("IOBluetooth"), .linkedFramework("IOKit"), .linkedFramework("QuartzCore"),
            .linkedFramework("UniformTypeIdentifiers"),
            .unsafeFlags(
                ["-Xlinker", "-F/System/Library/PrivateFrameworks", "-Xlinker", "-F/Library/Apple/System/Library/PrivateFrameworks"]
                    + ["SkyLight", "MultitouchSupport", "DisplayServices", "CoreBrightness", "BezelServices", "MobileDevice", "login"].flatMap { framework in
                        ["-Xlinker", "-weak_framework", "-Xlinker", framework]
                    })
        ]),

    // --- [TEST_SUPPORT]

    testSupport
]

let libraries = exported.map(\.target) + nativeTargets
let package = Package(
    name: "Rasm", defaultLocalization: "en", platforms: [.macOS(.v27)],
    products: libraries.map { .library(name: $0.name, targets: [$0.name] + ($0.type == .system ? [] : [nativeHeaders.name])) } + [.library(name: nativeHeaders.name, targets: [nativeHeaders.name])]
        + plugins.map { .plugin(name: $0.name, targets: [$0.name]) }, dependencies: catalog.map(\.dependency),
    targets: libraries + [nativeHeaders] + plugins + internalTargets + suites(of: testSupport, at: "tests/support/swift/TestSupportTests", Suite(["Concurrency", "Files"], metal: []))
        + exported.flatMap { module in module.suite.map { suites(of: module.target, $0) } ?? [] })
