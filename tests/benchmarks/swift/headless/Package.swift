// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("CoroutineAccessors"),
    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
    .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error),
    .treatWarning("UntypedThrows", as: .error)
]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

let suites: KeyValuePairs<String, KeyValuePairs<String, [String]>> = [
    "DataBenchmarks": ["Rasm": ["Encoding", "Search"]], "AppearanceBenchmarks": ["Rasm": ["Color", "Encoding"]], "ConcurrencyRPCBenchmarks": ["Rasm": ["Concurrency", "Encoding", "RPC"]],
    "InterfaceBenchmarks": ["Rasm": ["Interface"]], "WindowLayoutBenchmarks": ["Rasm": ["Desktop", "Interface"], "swift-tagged": ["Tagged"]]
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-headless-benchmarks", platforms: [.macOS(.v27)],
    dependencies: [
        .package(name: "Rasm", path: "../../../.."), .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.2"), .package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0")
    ],
    targets: suites.map { suite, packages in
        .executableTarget(
            name: suite, dependencies: [.product(name: "Benchmark", package: "benchmark")] + packages.flatMap { package, names in names.map { name in Target.Dependency.product(name: name, package: package) } },
            path: "Benchmarks/\(suite)", swiftSettings: swiftSettings, linkerSettings: linkerSettings, plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    })
