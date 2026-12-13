import Foundation
import System
import Testing
import XcodeProjectFormat

@testable import nx_swift_analyzer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let reference =
    #"<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000002" "#
    + #"BuildableName="Viewer.app" BlueprintName="Viewer" ReferencedContainer="container:Viewer.xcodeproj"/>"#
private let plans =
    #"<TestAction buildConfiguration="Debug"><TestPlans><TestPlanReference reference="container:Viewer.xctestplan" default="YES"/>"#
    + #"<TestPlanReference reference="container:Performance.xctestplan"/></TestPlans></TestAction>"#
private let configs = #"{ "kind": "group", "name": "Configs", "path": "Configs", "children": [ { "path": "Base.xcconfig" } ] },"#

// --- [MODELS] --------------------------------------------------------------------------

private final class Workspace {
    let root: FilePath = .init(URL.temporaryDirectory.appending(path: "nx-swift-analyzer-\(UUID().uuidString)").path(percentEncoded: false))

    init(_ files: [String: String]) throws {
        try files.forEach { path, content in
            let file = root.appending(path)
            try FileManager.default.createDirectory(atPath: file.removingLastComponent().string, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: URL(filePath: file.string))
        }
    }

    deinit { try? FileManager.default.removeItem(atPath: root.string) }

    subscript(_ relative: String) -> String { root.appending(relative).string }

    static func project(configurations: String = #""Debug", "Release""#, packages: String = "[]", files: [String] = [], settings: String = "", members: String = "[]") -> String {
        """
        {
          "default-configuration": "Release",
          "configurations": [ \(configurations) ],
          "localizations": { "development": "en", "supported": [ "Base" ] },
          "packages": \(packages),
          "files": [
            { "kind": "folder", "path": "Sources", "target-membership": [ "Viewer" ] },
            \(files.joined())
            { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/Viewer.app", "id": "A10000000000000000000001", "type": "wrapper.application", "index": false } ] },
          ],
          "targets": [
            {
              "name": "Viewer",
              "id": "A10000000000000000000002",
              "product": "Products/Viewer.app",
              "product-type": "application",
              "build-phases": [ "compile-sources", "frameworks", "resources" ],
              "build-settings": { "PRODUCT_BUNDLE_IDENTIFIER": "example.fixture.viewer", \(settings) },
              "package-product-members": \(members),
            },
          ],
          "build-settings": { "MARKETING_VERSION": "0.1.0", "PRODUCT_NAME": "$(TARGET_NAME)", "SDKROOT": "macosx" },
        }
        """
    }

    static func scheme(_ testActions: [String] = []) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme LastUpgradeVersion="2720" version="1.7">
            <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
                <BuildActionEntries>
                    <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">\(reference)</BuildActionEntry>
                </BuildActionEntries>
            </BuildAction>
            \(testActions.joined())
            <LaunchAction buildConfiguration="Debug"><BuildableProductRunnable runnableDebuggingMode="0">\(reference)</BuildableProductRunnable></LaunchAction>
        </Scheme>
        """
    }

    static func plist(_ entries: String = "") -> String { #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>"# + entries + "</dict></plist>" }

    func viewerScheme(plans: [TestPlan] = [], tested: [Buildable] = []) -> Scheme {
        let container = self["Viewer.xcodeproj"]
        let buildable = Buildable(container: container, target: "A10000000000000000000002")
        return Scheme(
            name: "Viewer", file: self["Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme"], containers: [container],
            actions: Actions(build: [buildable], analyze: [buildable], test: [buildable] + tested, archive: [buildable]), plans: plans, tests: !plans.isEmpty, launch: "Debug",
            archive: Archive(configuration: "Release", feed: nil))
    }

    func viewer(schemes: [Scheme] = [], inputs: [String] = [], projects: [String] = [], products: [String: [String]] = [:]) -> Container {
        Container(path: self["Viewer.xcodeproj"], schemes: schemes, configurations: ["Debug", "Release"], inputs: inputs, projects: projects, products: products, buildFiles: [self["Sources"]])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct AnalyzerSmokeTests {
    @Test func defaultProject_declaresSchemesConfigurationsAndBuiltFolders() throws {
        let workspace = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(), "Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme": Workspace.scheme()])
        let scheme = workspace.viewerScheme()

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [workspace.viewer(schemes: [scheme])], failures: [:]))
    }

    @Test func baseConfigurations_areInputs() throws {
        let configurations = #"{ "name": "Debug", "file": "Configs/Base.xcconfig" }, { "name": "Release", "file": "Configs/Base.xcconfig" }"#
        let workspace = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(configurations: configurations, files: [configs]), "Configs/Base.xcconfig": "SWIFT_VERSION = 6.0\n"])

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [workspace.viewer(inputs: [workspace["Configs/Base.xcconfig"]])], failures: [:]))
    }

    @Test func localPackages_areProjectsHoldingTheProductsTheirTargetsLink() throws {
        let packages = #"[ { "kind": "local", "path": "Core" }, { "kind": "local", "path": "Unlinked" }, { "kind": "remote", "repository": "https://github.com/apple/swift-argument-parser" } ]"#
        let members =
            #"[ { "package": "Core", "product-name": "CoreKit", "build-phase": { "build-phase": "frameworks" } }, "#
            + #"{ "package": "swift-argument-parser", "product-name": "ArgumentParser", "build-phase": { "build-phase": "frameworks" } } ]"#
        let workspace = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(packages: packages, members: members), "Core/Package.swift": "", "Unlinked/Package.swift": ""])
        let products = [workspace["Core"]: ["CoreKit"], workspace["Unlinked"]: []]

        #expect(
            report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [workspace.viewer(projects: [workspace["Core"], workspace["Unlinked"]], products: products)], failures: [:]))
    }

    @Test func testPlans_makeTheSchemeTestAndMarkItsDefault() throws {
        let plan = #"{"testTargets":[{"target":{"containerPath":"container:Viewer.xcodeproj","identifier":"ViewerTests"}}]}"#
        let workspace = try Workspace([
            "Viewer.xcodeproj/project.xcproj": Workspace.project(), "Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme": Workspace.scheme([plans]), "Viewer.xctestplan": plan,
            "Performance.xctestplan": "{}"
        ])
        let scheme = workspace.viewerScheme(
            plans: [TestPlan(name: "Viewer", default: true), TestPlan(name: "Performance", default: false)], tested: [Buildable(container: workspace["Viewer.xcodeproj"], target: "ViewerTests")])

        let inputs = ["Performance.xctestplan", "Viewer.xctestplan"].map { file in workspace[file] }

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [workspace.viewer(schemes: [scheme], inputs: inputs)], failures: [:]))
    }

    @Test func locatedSettings_areInputsFromProjectAndIncludedConfigurations() throws {
        let configurations = #"{ "name": "Debug", "file": "Configs/Base.xcconfig" }, { "name": "Release", "file": "Configs/Base.xcconfig" }"#
        let workspace = try Workspace([
            "Viewer.xcodeproj/project.xcproj": Workspace.project(configurations: configurations, files: [configs], settings: #""INFOPLIST_FILE": "$(SRCROOT)/Info.plist""#),
            "Configs/Base.xcconfig": "#include \"Shared.xcconfig\"\n#include? \"Local.xcconfig\"\nCODE_SIGN_ENTITLEMENTS = $(TARGET_NAME).entitlements // signed\n",
            "Configs/Shared.xcconfig": "SWIFT_VERSION = 6.0\n", "Info.plist": Workspace.plist(), "Viewer.entitlements": ""
        ])
        let inputs = ["Configs/Base.xcconfig", "Configs/Shared.xcconfig", "Info.plist", "Viewer.entitlements"].map { file in workspace[file] }

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [workspace.viewer(inputs: inputs)], failures: [:]))
    }

    @Test func conditionalSettingsOfConfigurationFiles_applyInTheirConfiguration() throws {
        let configurations = #"{ "name": "Debug", "file": "Configs/Base.xcconfig" }, { "name": "Release", "file": "Configs/Base.xcconfig" }"#
        let workspace = try Workspace([
            "Viewer.xcodeproj/project.xcproj": Workspace.project(configurations: configurations, files: [configs]),
            "Configs/Base.xcconfig": "CODE_SIGN_ENTITLEMENTS = Debug.entitlements\nCODE_SIGN_ENTITLEMENTS[config=Release] = Release.entitlements\n", "Debug.entitlements": "",
            "Release.entitlements": ""
        ])
        let inputs = ["Configs/Base.xcconfig", "Debug.entitlements", "Release.entitlements"].map { file in workspace[file] }

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [workspace.viewer(inputs: inputs)], failures: [:]))
    }

    @Test func locatedSettings_resolveExpressionsThroughIncludes() throws {
        let configurations = #"{ "name": "Debug", "file": "Configs/Base.xcconfig" }, { "name": "Release", "file": "Configs/Base.xcconfig" }"#
        let workspace = try Workspace([
            "Viewer.xcodeproj/project.xcproj": Workspace.project(configurations: configurations, files: [configs]),
            "Configs/Base.xcconfig": "#include \"Shared.xcconfig\"\nCODE_SIGN_ENTITLEMENTS = $(SIGNING_FOLDER)/Viewer.entitlements\n", "Configs/Shared.xcconfig": "SIGNING_FOLDER = Signing\n",
            "Signing/Viewer.entitlements": ""
        ])
        let inputs = ["Configs/Base.xcconfig", "Configs/Shared.xcconfig", "Signing/Viewer.entitlements"].map { file in workspace[file] }

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [workspace.viewer(inputs: inputs)], failures: [:]))
    }

    @Test func unresolvedLocatedSettings_areFailuresOfTheirContainer() throws {
        let workspace = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(settings: #""INFOPLIST_FILE": "$(PLATFORM_DIR)/Info.plist""#)])
        let failure = "\(workspace["Viewer.xcodeproj"]) missing target Viewer INFOPLIST_FILE resolves to nothing"

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [], failures: [workspace["Viewer.xcodeproj"]: failure]))
    }

    @Test func archiveConfiguration_decidesWhetherTheSchemeInstalls() throws {
        let settings = #""SKIP_INSTALL[config=Release]": "YES""#
        let archiving = #"<ArchiveAction buildConfiguration="Debug" revealArchiveInOrganizer="YES"/>"#
        let skipped = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(settings: settings), "Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme": Workspace.scheme()])
        let debug = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(settings: settings), "Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme": Workspace.scheme([archiving])])

        #expect(report([skipped.root.appending("Viewer.xcodeproj")]).containers.flatMap(\.schemes).map(\.archive) == [nil])
        #expect(report([debug.root.appending("Viewer.xcodeproj")]).containers.flatMap(\.schemes).map(\.archive) == [Archive(configuration: "Debug", feed: nil)])
    }

    @Test func feedOfTheArchivedInfoPlist_resolvesLiteralAndBuildSettingExpressions() throws {
        let configurations = #"{ "name": "Debug", "file": "Configs/Base.xcconfig" }, { "name": "Release", "file": "Configs/Base.xcconfig" }"#
        let settings = #""INFOPLIST_FILE": "$(SRCROOT)/Info.plist""#
        let scheme = "Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme"
        let literal = Workspace.plist("<key>SUFeedURL</key><string>https://updates.example.com/Viewer/appcast.xml</string>")
        let macro = Workspace.plist("<key>SUFeedURL</key><string>$(SPARKLE_FEED_URL)</string>")
        let xcconfig = "SPARKLE_FEED_URL = https:/$()/updates.example.com/$(PRODUCT_NAME)/appcast.xml\n"
        let fedLiteral = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(settings: settings), scheme: Workspace.scheme(), "Info.plist": literal])
        let fedMacro = try Workspace([
            "Viewer.xcodeproj/project.xcproj": Workspace.project(configurations: configurations, files: [configs], settings: settings), "Configs/Base.xcconfig": xcconfig, scheme: Workspace.scheme(),
            "Info.plist": macro
        ])
        let fedKey = try Workspace([
            "Viewer.xcodeproj/project.xcproj": Workspace.project(settings: #""INFOPLIST_FILE": "$(SRCROOT)/Info.plist", "INFOPLIST_KEY_SUFeedURL": "https://updates.example.com/Viewer/appcast.xml""#),
            scheme: Workspace.scheme(), "Info.plist": Workspace.plist()
        ])
        let unfed = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(settings: settings), scheme: Workspace.scheme(), "Info.plist": Workspace.plist()])
        let archives = [fedLiteral, fedMacro, fedKey, unfed].flatMap { workspace in report([workspace.root.appending("Viewer.xcodeproj")]).containers.flatMap(\.schemes).map(\.archive) }

        #expect(
            archives == [
                Archive(configuration: "Release", feed: "https://updates.example.com/Viewer/appcast.xml"), Archive(configuration: "Release", feed: "https://updates.example.com/Viewer/appcast.xml"),
                Archive(configuration: "Release", feed: "https://updates.example.com/Viewer/appcast.xml"), Archive(configuration: "Release", feed: nil)
            ])
    }

    @Test func undecodableInfoPlists_areFailuresOfTheirContainer() throws {
        let workspace = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(settings: #""INFOPLIST_FILE": "$(SRCROOT)/Info.plist""#), "Info.plist": "not a property list"])
        let failure = try #require(report([workspace.root.appending("Viewer.xcodeproj")]).failures[workspace["Viewer.xcodeproj"]])

        #expect(failure.hasPrefix("\(workspace["Info.plist"]) undecodable "))
    }

    @Test func workspaces_listTheirProjects() throws {
        let workspace = try Workspace([
            "Viewer.xcodeproj/project.xcproj": Workspace.project(),
            "Apps.xcworkspace/contents.xcworkspacedata": #"<?xml version="1.0" encoding="UTF-8"?><Workspace version="1.0"><FileRef location="group:Viewer.xcodeproj"/></Workspace>"#
        ])
        let listed = Container(path: workspace["Apps.xcworkspace"], schemes: [], configurations: [], inputs: [], projects: [workspace["Viewer.xcodeproj"]], products: [:], buildFiles: [])

        #expect(report([workspace.root.appending("Viewer.xcodeproj"), workspace.root.appending("Apps.xcworkspace")]) == Report(containers: [workspace.viewer(), listed], failures: [:]))
    }

    @Test func missingReferences_areFailuresOfTheirContainer() throws {
        let workspace = try Workspace(["Viewer.xcodeproj/project.xcproj": Workspace.project(configurations: #"{ "name": "Debug", "file": "Configs/Base.xcconfig" }, "Release""#, files: [configs])])
        let failure = "\(workspace["Viewer.xcodeproj"]) missing project baseConfigurationReference: \(workspace["Configs/Base.xcconfig"])"

        #expect(report([workspace.root.appending("Viewer.xcodeproj")]) == Report(containers: [], failures: [workspace["Viewer.xcodeproj"]: failure]))
    }

    @Test func undecodableProjects_areFailuresOfTheirContainer() throws {
        let workspace = try Workspace(["Viewer.xcodeproj/project.xcproj": "not json at all"])
        let failure = try #require(report([workspace.root.appending("Viewer.xcodeproj")]).failures[workspace["Viewer.xcodeproj"]])

        #expect(failure.hasPrefix("\(workspace["Viewer.xcodeproj"]) undecodable "))
    }

    @Test func version_writesMarketingVersionAndKeepsTheRest() throws {
        let written = try XCSchema.Project(jsonRepresentation: Data(Workspace.project().utf8)).jsonRepresentation()
        let next = try versioned(written, to: "2.0.0")

        #expect(try versioned(written, to: nil).buildSettings[marketingSetting]?.text == "0.1.0")
        #expect(next.buildSettings[marketingSetting]?.text == "2.0.0")
        #expect(try next.jsonRepresentation() == Data(try #require(String(bytes: written, encoding: .utf8)).replacing(#""MARKETING_VERSION": "0.1.0""#, with: #""MARKETING_VERSION": "2.0.0""#).utf8))
    }

    @Test func version_refusesAProjectXcodeWouldRewrite() {
        let refused = #expect(throws: AnalyzerError.self) { try versioned(Data(Workspace.project().utf8), to: "2.0.0") }
        #expect(
            refused.map { error in
                switch error {
                case .rewrittenInput: true
                case .unreadable, .undecodable, .unencodable, .unwritable, .missing, .unresolved, .emptyInput: false
                }
            } == true)
    }

    @Test func version_readsAProjectXcodeWouldRewrite() throws { #expect(try versioned(Data(Workspace.project().utf8), to: nil).buildSettings[marketingSetting]?.text == "0.1.0") }
}
