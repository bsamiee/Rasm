// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .strictMemorySafety(), .unsafeFlags(["-Xcc", "-std=c23"]),
    .unsafeFlags(["-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error),
    .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]

let benchmark: Target.Dependency = .product(name: "Benchmark", package: "benchmark")

let suites: KeyValuePairs<String, KeyValuePairs<String, [String]>> = [
    "DataBenchmarks": ["Rasm": ["Encoding", "Errors", "Search"]], "WindowLayoutBenchmarks": ["Rasm": ["WindowLayout"], "swift-tagged": ["Tagged"]], "AppearanceBenchmarks": ["Rasm": ["Color"]],
    "MotionBenchmarks": ["Rasm": ["Motion"]], "OverlaysBenchmarks": ["Rasm": ["Motion", "Overlays"]], "ConcurrencyRPCBenchmarks": ["Rasm": ["Concurrency", "Encoding", "Errors", "RPC"]],
    "MetalBenchmarks": ["Rasm": ["Errors", "MetalPipeline", "TestSupport"]], "ScalingBenchmarks": ["Rasm": ["Color", "Search", "WindowLayout"]]
]

// --- [MODELS] --------------------------------------------------------------------------

let suiteTargets: [Target] = suites.map { suite, packages in
    let products: [Target.Dependency] = packages.flatMap { package, names in names.map { name in .product(name: name, package: package) } }
    let importsTesting = packages.contains { _, names in names.contains("TestSupport") }
    return .executableTarget(
        name: suite, dependencies: ["BenchmarkSupport", benchmark] + products, path: "Benchmarks/\(suite)", swiftSettings: swiftSettings,
        linkerSettings: importsTesting ? [.unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "Testing"])] : [], plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-benchmarks", platforms: [.macOS(.v27)],
    dependencies: [
        .package(name: "Rasm", path: "../../.."), .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.2"), .package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0")
    ], targets: [.target(name: "BenchmarkSupport", dependencies: [benchmark], swiftSettings: swiftSettings)] + suiteTargets)
