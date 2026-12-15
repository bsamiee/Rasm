// swift-tools-version: 6.4
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableUpcomingFeature("ObjCAsyncBridgeImmediateTask"),
    .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
    .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]), .unsafeFlags(["-Osize"], .when(configuration: .release)),
    .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "VisionRecognition", platforms: [.macOS(.v27)], products: [.library(name: "VisionRecognition", targets: ["VisionRecognition"])],
    targets: [.target(name: "VisionRecognition", path: ".", exclude: ["Package.swift"], swiftSettings: swiftSettings)])
