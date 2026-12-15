// swift-tools-version: 6.4
import Foundation
import PackageDescription

// --- [CONSTANTS] -----------------------------------------------------------------------

let abiPath = URL(filePath: "../DarwinExportsABI", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL.path(
    percentEncoded: false)
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"), .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableUpcomingFeature("ObjCAsyncBridgeImmediateTask"),
    .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(),
    .unsafeFlags(["-Xcc", "-std=\(CLanguageStandard.c2x.rawValue)", "-Xcc", "-I\(abiPath)", "-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]),
    .unsafeFlags(["-Osize"], .when(configuration: .release)), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("NoUseUnstructuredThrowingTask", as: .error),
    .treatWarning("StrictLanguageFeatures", as: .error)
]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "DarwinExports", platforms: [.macOS(.v27)], products: [.library(name: "DarwinExports", type: .dynamic, targets: ["DarwinExports"])], dependencies: [.package(path: "../VisionRecognition")],
    targets: [
        .target(
            name: "DarwinExports", dependencies: [.product(name: "VisionRecognition", package: "VisionRecognition")], path: ".", exclude: ["Package.swift"], swiftSettings: swiftSettings,
            linkerSettings: linkerSettings)
    ])
