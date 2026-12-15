// swift-tools-version: 6.5
import Foundation
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let workspace = URL(filePath: "../../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-metal-benchmarks", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableUpcomingFeature("ObjCAsyncBridgeImmediateTask"), .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
        .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
    ], traits: [.trait(name: "AllocationCounting")],
    dependencies: [
        .package(path: workspace.path(percentEncoded: false)), .package(path: "../../../support/swift/BenchmarkSupport"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.4", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))])
    ],
    targets: [
        .executableTarget(
            name: "MetalBenchmarks",
            dependencies: [
                .product(name: "Benchmark", package: "benchmark"), .product(name: "BenchmarkSupport", package: "BenchmarkSupport"), .product(name: "Color", package: workspaceIdentity),
                .product(name: "Effects", package: workspaceIdentity), .product(name: "Interface", package: workspaceIdentity), .product(name: "Rendering", package: workspaceIdentity)
            ], path: "Benchmarks/MetalBenchmarks",
            swiftSettings: [
                .defaults, .unsafeFlags(["-Xcc", "-std=\(CLanguageStandard.c2x.rawValue)", "-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"])
            ], linkerSettings: [.unsafeFlags(["-Xlinker", "-fatal_warnings"]), .linkedFramework("Metal"), .linkedFramework("MetalFX"), .linkedFramework("CoreGraphics")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    ])
