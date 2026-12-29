// swift-tools-version: 6.5
import Foundation
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let workspace = URL(filePath: "../../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent

let suites: [(name: String, products: [String], resources: [Resource], exclude: [String])] = [
    ("AppearanceBenchmarks", ["Color"], [], []), ("ConcurrencyRPCBenchmarks", ["Concurrency", "Files", "JSONRPC"], [], []),
    ("DataBenchmarks", ["Containers", "Encoding", "Search"], [.copy("Fixtures/session.jsonl")], ["Fixtures/record-session.sh"]), ("InterfaceBenchmarks", ["Canvas", "Interface"], [], []),
    ("WindowLayoutBenchmarks", ["Desktop"], [], [])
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
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.44.1", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))])
    ],
    targets: suites.map { suite in
        .executableTarget(
            name: suite.name,
            dependencies: [.product(name: "Benchmark", package: "benchmark"), .product(name: "BenchmarkSupport", package: "BenchmarkSupport")]
                + suite.products.map { .product(name: $0, package: workspaceIdentity) }, path: "Benchmarks/\(suite.name)", exclude: suite.exclude, resources: suite.resources,
            swiftSettings: [
                .defaults,
                .unsafeFlags([
                    "-Xcc", "-std=c2y", "-Xcc", "-I\(workspace.appending(path: "libs/cpp").path(percentEncoded: false))", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend",
                    "1000"
                ])
            ] + (suite.resources.isEmpty ? [.unsafeFlags(["-warn-soft-deprecated"])] : []), linkerSettings: [.unsafeFlags(["-Xlinker", "-fatal_warnings"])],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    })
