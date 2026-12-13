// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("CoroutineAccessors"),
    .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
    .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

let benchmark: Target.Dependency = .product(name: "Benchmark", package: "benchmark")

let suites: KeyValuePairs<String, KeyValuePairs<String, [String]>> = [
    "DataBenchmarks": ["Rasm": ["Encoding", "Search"]], "WindowLayoutBenchmarks": ["Rasm": ["Desktop", "Interface"], "swift-tagged": ["Tagged"]], "AppearanceBenchmarks": ["Rasm": ["Color"]],
    "MotionBenchmarks": ["Rasm": ["Interface"]], "OverlaysBenchmarks": ["Rasm": ["Interface"]], "ConcurrencyRPCBenchmarks": ["Rasm": ["Concurrency", "Encoding", "RPC"]],
    "MetalBenchmarks": ["Rasm": ["Encoding", "Rendering", "ShaderLayout", "TestSupport"]], "ScalingBenchmarks": ["Rasm": ["Color", "Desktop", "Search"]]
]

// --- [MODELS] --------------------------------------------------------------------------

let suiteTargets: [Target] = suites.map { suite, packages in
    .executableTarget(
        name: suite, dependencies: ["BenchmarkSupport", benchmark] + packages.flatMap { package, names in names.map { name in Target.Dependency.product(name: name, package: package) } },
        path: "Benchmarks/\(suite)", swiftSettings: swiftSettings, linkerSettings: linkerSettings, plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-benchmarks", platforms: [.macOS(.v27)],
    dependencies: [
        .package(name: "Rasm", path: "../../.."), .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.2"), .package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0")
    ], targets: [.target(name: "BenchmarkSupport", dependencies: [benchmark], swiftSettings: swiftSettings)] + suiteTargets)
