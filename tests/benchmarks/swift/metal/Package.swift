// swift-tools-version: 6.4
import Foundation
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
    .unsafeFlags(["-Xcc", "-std=\(CLanguageStandard.c2x.rawValue)", "-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]),
    .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]
let workspace = URL(filePath: "../../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-metal-benchmarks", platforms: [.macOS(.v27)], traits: [.trait(name: "AllocationCounting")],
    dependencies: [
        .package(path: workspace.path(percentEncoded: false)), .package(path: "../../../support/swift/BenchmarkSupport"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.4", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))]),
        .package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.3")
    ],
    targets: [
        .executableTarget(
            name: "MetalBenchmarks",
            dependencies: [
                .product(name: "Benchmark", package: "benchmark"), .product(name: "BenchmarkSupport", package: "BenchmarkSupport"), .product(name: "Color", package: workspaceIdentity),
                .product(name: "Effects", package: workspaceIdentity), .product(name: "Interface", package: workspaceIdentity), .product(name: "Rendering", package: workspaceIdentity),
                .product(name: "Subprocess", package: "swift-subprocess")
            ], path: "Benchmarks/MetalBenchmarks", swiftSettings: swiftSettings,
            linkerSettings: [.linkedFramework("Metal"), .linkedFramework("MetalFX"), .linkedFramework("CoreGraphics"), .unsafeFlags(["-Xlinker", "-fatal_warnings"])],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    ])
