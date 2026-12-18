// swift-tools-version: 6.5
import PackageDescription

// --- [COMPOSITION] ---------------------------------------------------------------------

let support: Target = .target(
    name: "BenchmarkSupport", dependencies: [.product(name: "Benchmark", package: "benchmark")], path: ".",
    swiftSettings: [.defaults, .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"])])

let package = Package(
    name: support.name, platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error),
        .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error), .treatWarning("UntypedThrows", as: .error)
    ], products: [.library(name: support.name, targets: [support.name])], dependencies: [.package(url: "https://github.com/ordo-one/benchmark", from: "1.44.0", traits: [])], targets: [support])
