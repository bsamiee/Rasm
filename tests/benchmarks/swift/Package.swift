// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .strictMemorySafety(),
    .unsafeFlags(["-Xcc", "-std=c23"]),
    .unsafeFlags(["-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "200"]),
    .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error),
    .treatWarning("NoUseUnstructuredThrowingTask", as: .error),
    .treatWarning("StrictLanguageFeatures", as: .error),
]

let benchmarkDependency: Target.Dependency = .product(name: "Benchmark", package: "benchmark")
let benchmarkPlugin: Target.PluginUsage = .plugin(name: "BenchmarkPlugin", package: "benchmark")

// --- [MODELS] --------------------------------------------------------------------------

let supportTargets: [Target] = [
    .target(
        name: "BenchmarkSupport",
        dependencies: [benchmarkDependency],
        path: "Sources/BenchmarkSupport",
    )
]

let benchmarkTargets: [Target] = [
    .executableTarget(
        name: "DataBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "Encoding", package: "Rasm"),
            .product(name: "Errors", package: "Rasm"),
            .product(name: "Search", package: "Rasm"),
        ],
        path: "Benchmarks/DataBenchmarks",
        plugins: [benchmarkPlugin],
    ),
    .executableTarget(
        name: "WindowLayoutBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "WindowLayout", package: "Rasm"),
        ],
        path: "Benchmarks/WindowLayoutBenchmarks",
        plugins: [benchmarkPlugin],
    ),
    .executableTarget(
        name: "AppearanceBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "Color", package: "Rasm"),
        ],
        path: "Benchmarks/AppearanceBenchmarks",
        plugins: [benchmarkPlugin],
    ),
    .executableTarget(
        name: "MotionBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "Motion", package: "Rasm"),
        ],
        path: "Benchmarks/MotionBenchmarks",
        plugins: [benchmarkPlugin],
    ),
    .executableTarget(
        name: "OverlaysBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "Motion", package: "Rasm"),
            .product(name: "Overlays", package: "Rasm"),
        ],
        path: "Benchmarks/OverlaysBenchmarks",
        plugins: [benchmarkPlugin],
    ),
    .executableTarget(
        name: "ConcurrencyRPCBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "Concurrency", package: "Rasm"),
            .product(name: "Encoding", package: "Rasm"),
            .product(name: "Errors", package: "Rasm"),
            .product(name: "RPC", package: "Rasm"),
        ],
        path: "Benchmarks/ConcurrencyRPCBenchmarks",
        plugins: [benchmarkPlugin],
    ),
    .executableTarget(
        name: "MetalBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "MetalPipeline", package: "Rasm"),
            .product(name: "TestSupport", package: "Rasm"),
        ],
        path: "Benchmarks/MetalBenchmarks",
        plugins: [benchmarkPlugin],
    ),
    .executableTarget(
        name: "ScalingBenchmarks",
        dependencies: [
            "BenchmarkSupport",
            benchmarkDependency,
            .product(name: "Color", package: "Rasm"),
            .product(name: "Search", package: "Rasm"),
            .product(name: "WindowLayout", package: "Rasm"),
        ],
        path: "Benchmarks/ScalingBenchmarks",
        plugins: [benchmarkPlugin],
    ),
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-benchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(name: "Rasm", path: "../../.."),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.2"),
    ],
    targets: supportTargets + benchmarkTargets,
)

for target: Target in package.targets {
    target.swiftSettings = swiftSettings + (target.swiftSettings ?? [])
}
