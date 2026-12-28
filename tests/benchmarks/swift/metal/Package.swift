// swift-tools-version: 6.5
import Foundation
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let workspace = URL(filePath: "../../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-metal-benchmarks", platforms: [.macOS(.v27)],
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
    targets: [
        .executableTarget(
            name: "MetalBenchmarks",
            dependencies: [
                .product(name: "Benchmark", package: "benchmark"), .product(name: "BenchmarkSupport", package: "BenchmarkSupport"), .product(name: "ChartsLayout", package: workspaceIdentity),
                .product(name: "Color", package: workspaceIdentity),
                .product(name: "Effects", package: workspaceIdentity), .product(name: "EffectsLayout", package: workspaceIdentity), .product(name: "Fixtures", package: workspaceIdentity),
                .product(name: "Imaging", package: workspaceIdentity), .product(name: "ImagingLayout", package: workspaceIdentity), .product(name: "ReconstructionLayout", package: workspaceIdentity),
                .product(name: "Rendering", package: workspaceIdentity), .product(name: "ShadingLayout", package: workspaceIdentity), .product(name: "SimulationLayout", package: workspaceIdentity), .product(name: "Vector", package: workspaceIdentity),
                .product(name: "VectorLayout", package: workspaceIdentity), .product(name: "Viewport", package: workspaceIdentity),
                .product(name: "ViewportLayout", package: workspaceIdentity)
            ], path: "Benchmarks/MetalBenchmarks",
            swiftSettings: [
                .defaults,
                .unsafeFlags([
                    "-Xcc", "-std=c2y", "-Xcc", "-I\(workspace.appending(path: "libs/cpp").path(percentEncoded: false))", "-warn-soft-deprecated", "-Xfrontend",
                    "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"
                ])
            ], linkerSettings: [.unsafeFlags(["-Xlinker", "-fatal_warnings"]), .linkedFramework("Metal"), .linkedFramework("MetalFX"), .linkedFramework("CoreGraphics")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    ])
