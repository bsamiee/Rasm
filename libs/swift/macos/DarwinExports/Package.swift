// swift-tools-version: 6.5
import Foundation
import PackageDescription

// --- [VALUES] --------------------------------------------------------------------------

let workspace = URL(filePath: "../../../..", directoryHint: .isDirectory, relativeTo: URL(filePath: Context.packageDirectory, directoryHint: .isDirectory)).standardizedFileURL
let workspaceIdentity = (workspace.pathExtension == "git" ? workspace.deletingPathExtension() : workspace).lastPathComponent

let compilerFlags = SwiftSetting.unsafeFlags(["-Xcc", "-std=c2y", "-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"])
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]

// --- [COMPOSITION] ---------------------------------------------------------------------

let package = Package(
    name: "DarwinExports", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableExperimentalFeature("Lifetimes"), .enableExperimentalFeature("LiteralExpressions"), .strictMemorySafety(), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error),
        .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
    ], products: [.library(name: "DarwinExports", type: .dynamic, targets: ["DarwinExports"]), .library(name: "DarwinExportsABI", targets: ["DarwinExportsABI"])],
    dependencies: [
        .package(path: workspace.path(percentEncoded: false)), .package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"),
        .package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.2")
    ],
    targets: [
        .systemLibrary(name: "DarwinExportsABI", path: "include"),
        .target(
            name: "DarwinExports", dependencies: ["DarwinExportsABI"] + ["Concurrency", "Encoding", "VisionRecognition"].map { .product(name: $0, package: workspaceIdentity) }, path: "Exports",
            swiftSettings: [.defaults, .treatWarning("UntypedThrows", as: .error), compilerFlags, .unsafeFlags(["-Osize"], .when(configuration: .release))], linkerSettings: linkerSettings),
        .testTarget(
            name: "DarwinExportsTests",
            dependencies: [
                "DarwinExports", "DarwinExportsABI", .product(name: "CustomDump", package: "swift-custom-dump"), .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting")
            ], swiftSettings: [.defaults, compilerFlags], linkerSettings: linkerSettings),
        .testTarget(
            name: "DarwinExportsVisionTests", dependencies: ["DarwinExports", "DarwinExportsABI"], swiftSettings: [.defaults, compilerFlags],
            linkerSettings: linkerSettings + [.linkedFramework("Vision")])
    ])
