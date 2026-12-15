// swift-tools-version: 6.5
import PackageDescription

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "BenchmarkSupport", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableUpcomingFeature("ObjCAsyncBridgeImmediateTask"), .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
        .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
    ], products: [.library(name: "BenchmarkSupport", targets: ["BenchmarkSupport"])], dependencies: [.package(url: "https://github.com/ordo-one/benchmark", from: "1.43.4", traits: [])],
    targets: [
        .target(
            name: "BenchmarkSupport", dependencies: [.product(name: "Benchmark", package: "benchmark")], path: ".", sources: ["Measurement.swift"],
            swiftSettings: [.defaults, .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"])])
    ])
