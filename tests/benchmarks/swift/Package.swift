// swift-tools-version: 6.5
import Foundation
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let workspace = URL(filePath: "../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent

let swiftSettings: [SwiftSetting] = [.defaults, .unsafeFlags(["-Xcc", "-std=c2y", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"])]
let benchmarkSettings = swiftSettings + [SwiftSetting.treatWarning("UntypedThrows", as: .error)]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]
let softDeprecations = SwiftSetting.unsafeFlags(["-warn-soft-deprecated"])

let benchmark = Target.Dependency.product(name: "Benchmark", package: "benchmark")
let support = Target.target(name: "BenchmarkSupport", dependencies: [benchmark], path: "Support", swiftSettings: benchmarkSettings + [softDeprecations])

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor func suite(_ name: String, _ products: [String], exclude: [String] = [], resources: [Resource] = [], linker: [LinkerSetting] = []) -> Target {
    .executableTarget(
        name: name, dependencies: [benchmark, .target(name: support.name)] + products.map { .product(name: $0, package: workspaceIdentity) }, path: "Benchmarks/\(name)", exclude: exclude,
        resources: resources, swiftSettings: benchmarkSettings + (resources.isEmpty ? [softDeprecations] : []), linkerSettings: linkerSettings + linker,
        plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-benchmarks", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error),
        .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
    ], traits: [.trait(name: "AllocationCounting")],
    dependencies: [
        .package(path: workspace.path(percentEncoded: false)),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.1", traits: [.trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounting"]))])
    ],
    targets: [
        support, .testTarget(name: "BenchmarkSupportTests", dependencies: [.target(name: support.name), benchmark], swiftSettings: swiftSettings + [softDeprecations], linkerSettings: linkerSettings),
        suite("AppearanceBenchmarks", ["Color"]), suite("ConcurrencyRPCBenchmarks", ["Concurrency", "Files", "JSONRPC"]),
        suite("DataBenchmarks", ["Containers", "Encoding", "Search"], exclude: ["Fixtures/record-session.sh"], resources: [.copy("Fixtures/session.jsonl")]),
        suite("InterfaceBenchmarks", ["Canvas", "Color", "Interface"]),
        suite(
            "MetalBenchmarks",
            [
                "ChartsLayout", "Color", "Containers", "Effects", "EffectsLayout", "Fixtures", "Imaging", "ImagingLayout", "ParametersLayout", "ReconstructionLayout", "Rendering", "ShadingLayout",
                "SimulationLayout", "Vector", "VectorLayout", "Viewport", "ViewportLayout"
            ], linker: [.linkedFramework("Metal"), .linkedFramework("MetalFX"), .linkedFramework("CoreGraphics")]), suite("WindowLayoutBenchmarks", ["Desktop", "Pointer"])
    ])
