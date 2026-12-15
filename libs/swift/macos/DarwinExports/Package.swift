// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableExperimentalFeature("Lifetimes"),
    .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
    .unsafeFlags(["-Xcc", "-std=\(CLanguageStandard.c2x.rawValue)", "-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]),
    .unsafeFlags(["-Osize"], .when(configuration: .release)), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error),
    .treatWarning("StrictLanguageFeatures", as: .error), .treatWarning("UntypedThrows", as: .error)
]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "DarwinExports", platforms: [.macOS(.v27)],
    products: [.library(name: "DarwinExports", type: .dynamic, targets: ["DarwinExports"]), .library(name: "DarwinExportsABI", targets: ["DarwinExportsABI"])],
    dependencies: [.package(path: "../VisionRecognition")],
    targets: [
        .systemLibrary(name: "DarwinExportsABI", path: "include"),
        .target(
            name: "DarwinExports", dependencies: ["DarwinExportsABI", .product(name: "VisionRecognition", package: "VisionRecognition")], path: ".", exclude: ["Package.swift", "include"],
            swiftSettings: swiftSettings, linkerSettings: linkerSettings)
    ])
