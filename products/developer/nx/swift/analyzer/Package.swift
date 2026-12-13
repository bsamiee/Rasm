// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("CoroutineAccessors"),
    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
    .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .treatAllWarnings(as: .error),
    .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]
let moduleSettings = swiftSettings + [.treatWarning("UntypedThrows", as: .error)]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "NxSwift", platforms: [.macOS(.v27)],
    dependencies: [.package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"), .package(url: "https://github.com/apple/xcode-project-format", from: "0.1.0")],
    targets: [
        .executableTarget(
            name: "nx-swift-analyzer", dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser"), .product(name: "XcodeProjectFormat", package: "xcode-project-format")],
            swiftSettings: moduleSettings, linkerSettings: linkerSettings),
        .testTarget(
            name: "AnalyzerTests", dependencies: ["nx-swift-analyzer", .product(name: "XcodeProjectFormat", package: "xcode-project-format")], swiftSettings: swiftSettings,
            linkerSettings: linkerSettings)
    ])
