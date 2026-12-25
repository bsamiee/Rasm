// swift-tools-version: 6.5
import Foundation
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let workspace = URL(filePath: "../../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent

let suites: KeyValuePairs<String, KeyValuePairs<String, [String]>> = [
    "AppearanceBenchmarks": [workspaceIdentity: ["Color", "Encoding"]], "ConcurrencyRPCBenchmarks": [workspaceIdentity: ["Concurrency", "Encoding", "JSONRPC"]],
    "DataBenchmarks": [workspaceIdentity: ["Encoding", "Search"]], "InterfaceBenchmarks": [workspaceIdentity: ["Interface"]],
    "WindowLayoutBenchmarks": [workspaceIdentity: ["Desktop", "Interface"], "swift-identified-collections": ["IdentifiedCollections"], "swift-tagged": ["Tagged"]]
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-headless-benchmarks", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error),
        .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error), .treatWarning("UntypedThrows", as: .error)
    ], traits: [.trait(name: "AllocationCounting")],
    dependencies: [
        .package(path: workspace.path(percentEncoded: false)), .package(path: "../../../support/swift/BenchmarkSupport"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.44.1", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))]),
        .package(url: "https://github.com/pointfreeco/swift-identified-collections", from: "1.1.1"), .package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0")
    ],
    targets: suites.map { suite, packages in
        .executableTarget(
            name: suite,
            dependencies: [.product(name: "Benchmark", package: "benchmark"), .product(name: "BenchmarkSupport", package: "BenchmarkSupport")]
                + packages.flatMap { package, names in names.map { name in Target.Dependency.product(name: name, package: package) } }, path: "Benchmarks/\(suite)",
            swiftSettings: [.defaults, .unsafeFlags(["-Xcc", "-std=c2y", "-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-fatal_warnings"])], plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    })
