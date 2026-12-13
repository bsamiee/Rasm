// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
    .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error),
    .treatWarning("UntypedThrows", as: .error)
]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

let suites: KeyValuePairs<String, KeyValuePairs<String, [String]>> = [
    "DataBenchmarks": ["Rasm": ["Encoding", "Search"]], "AppearanceBenchmarks": ["Rasm": ["Color", "Encoding"]], "ConcurrencyRPCBenchmarks": ["Rasm": ["Concurrency", "Encoding", "JSONRPC"]],
    "InterfaceBenchmarks": ["Rasm": ["Interface"]], "WindowLayoutBenchmarks": ["Rasm": ["Desktop", "Interface"], "swift-tagged": ["Tagged"]]
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-headless-benchmarks", platforms: [.macOS(.v27)], traits: [.trait(name: "AllocationCounting")],
    dependencies: [
        .package(name: "Rasm", path: "../../../.."), .package(path: "../../../support/swift/BenchmarkSupport"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.4", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))]),
        .package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0")
    ],
    targets: suites.map { suite, packages in
        .executableTarget(
            name: suite,
            dependencies: [.product(name: "Benchmark", package: "benchmark"), .product(name: "BenchmarkSupport", package: "BenchmarkSupport")]
                + packages.flatMap { package, names in names.map { name in Target.Dependency.product(name: name, package: package) } }, path: "Benchmarks/\(suite)", swiftSettings: swiftSettings,
            linkerSettings: linkerSettings, plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    })
