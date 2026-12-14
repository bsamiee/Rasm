// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
    .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "BenchmarkSupport", platforms: [.macOS(.v27)], products: [.library(name: "BenchmarkSupport", targets: ["BenchmarkSupport"])],
    dependencies: [.package(url: "https://github.com/ordo-one/benchmark", from: "1.43.4", traits: [])],
    targets: [.target(name: "BenchmarkSupport", dependencies: [.product(name: "Benchmark", package: "benchmark")], path: ".", sources: ["Measurement.swift"], swiftSettings: swiftSettings)])
