// swift-tools-version: 6.5
import Foundation
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let workspace = URL(filePath: "../../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent
let swiftFlags = SwiftSetting.unsafeFlags(["-Xcc", "-std=\(CLanguageStandard.c2x.rawValue)", "-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"])
let linkerFlags = LinkerSetting.unsafeFlags(["-Xlinker", "-fatal_warnings"])

let suites: KeyValuePairs<String, KeyValuePairs<String, [String]>> = [
    "DataBenchmarks": [workspaceIdentity: ["Encoding", "Search"]], "AppearanceBenchmarks": [workspaceIdentity: ["Color", "Encoding"]],
    "ConcurrencyRPCBenchmarks": [workspaceIdentity: ["Concurrency", "Encoding", "JSONRPC"]], "InterfaceBenchmarks": [workspaceIdentity: ["Interface"]],
    "WindowLayoutBenchmarks": [workspaceIdentity: ["Desktop", "Interface"], "swift-tagged": ["Tagged"]]
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-headless-benchmarks", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableUpcomingFeature("ObjCAsyncBridgeImmediateTask"), .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
        .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
    ], traits: [.trait(name: "AllocationCounting")],
    dependencies: [
        .package(path: workspace.path(percentEncoded: false)), .package(path: "../../../support/swift/BenchmarkSupport"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.4", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))]),
        .package(url: "https://github.com/pointfreeco/swift-tagged", from: "0.10.0")
    ],
    targets: suites.map { suite, packages in
        .executableTarget(
            name: suite,
            dependencies: [.product(name: "Benchmark", package: "benchmark"), .product(name: "BenchmarkSupport", package: "BenchmarkSupport")]
                + packages.flatMap { package, names in names.map { name in Target.Dependency.product(name: name, package: package) } }, path: "Benchmarks/\(suite)",
            swiftSettings: [.defaults, swiftFlags], linkerSettings: [linkerFlags], plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    })
