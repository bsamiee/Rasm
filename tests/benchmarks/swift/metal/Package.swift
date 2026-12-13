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

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "swift-metal-benchmarks", platforms: [.macOS(.v27)],
    dependencies: [.package(name: "Rasm", path: "../../../.."), .package(url: "https://github.com/ordo-one/benchmark", from: "1.43.2")],
    targets: [
        .executableTarget(
            name: "MetalBenchmarks",
            dependencies: [.product(name: "Benchmark", package: "benchmark"), .product(name: "Effects", package: "Rasm"), .product(name: "Encoding", package: "Rasm"), .product(name: "Rendering", package: "Rasm")],
            path: "Benchmarks/MetalBenchmarks", swiftSettings: swiftSettings, linkerSettings: [.linkedFramework("Metal"), .unsafeFlags(["-Xlinker", "-fatal_warnings"])],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")])
    ])
