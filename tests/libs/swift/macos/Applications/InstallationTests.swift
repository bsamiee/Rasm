import AppKit
import Applications
import Errors
import Foundation
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

private func withTemporaryBundle(_ populate: (URL) throws -> Void, verify: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appending(component: "app-fixture-\(UUID().uuidString)", directoryHint: .isDirectory)
    let bundle = root.appending(component: "Fixture.app", directoryHint: .isDirectory)
    let contents = bundle.appending(component: "Contents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    defer { do { try FileManager.default.removeItem(at: root) } catch { Issue.record(error) } }
    try populate(bundle)
    try verify(bundle)
}

private func writePlist(_ dictionary: [String: Any], to url: URL) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
    try data.write(to: url)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
struct InstallationTests {
    @Test
    func readsBundleMetadataDocumentTypesURLSchemesAndEmbeddedAppIntents() throws {
        try withTemporaryBundle { bundle in
            let contents = bundle.appending(component: "Contents", directoryHint: .isDirectory)
            let resources = contents.appending(component: "Resources", directoryHint: .isDirectory)
            let intentsDir = resources.appending(component: "Metadata.appintents", directoryHint: .isDirectory)
            let frameworks = contents.appending(component: "Frameworks", directoryHint: .isDirectory)
            let helperFramework = frameworks.appending(component: "HelperKit.framework", directoryHint: .isDirectory)
            let helperIntents = helperFramework.appending(components: "Resources", "Metadata.appintents", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: intentsDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: helperIntents, withIntermediateDirectories: true)

            let info: [String: Any] = [
                "CFBundleIdentifier": "com.rasm.fixture",
                "CFBundleName": "Fixture",
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "45",
                "LSUIElement": true,
                "AutomationServerClaim": ["prefixes": ["com.rasm."], "server": "fixture", "scope": "all"],
                "CFBundleURLTypes": [["CFBundleURLSchemes": ["rasm-fix", "rasm-fix"]]],
                "CFBundleDocumentTypes": [
                    ["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["com.rasm.doc"]]
                ],
                "UTExportedTypeDeclarations": [
                    ["UTTypeIdentifier": "com.rasm.doc", "UTTypeTagSpecification": ["public.filename-extension": ["RASM", "rasm"]]]
                ],
            ]
            try writePlist(info, to: contents.appending(component: "Info.plist"))

            let appActions = #"{"actions":{"run":{"identifier":"run","title":{"key":"Run"},"openAppWhenRun":true,"parameters":[{"name":"target","isOptional":false}]}}}"#
            try Data(appActions.utf8).write(to: intentsDir.appending(component: "extract.actionsdata"))
            let packageData = #"{"includes":["9HelperKit"]}"#
            try Data(packageData.utf8).write(to: intentsDir.appending(component: "extract.packagedata"))

            let helperActions = #"{"actions":{"inspect":{"identifier":"inspect","openAppWhenRun":false,"parameters":[]}}}"#
            try Data(helperActions.utf8).write(to: helperIntents.appending(component: "extract.actionsdata"))
        } verify: { bundle in
            let installation = try Installation(at: bundle)
            let matchesMetadata =
                installation.identifier == "com.rasm.fixture"
                && installation.bundleName == "Fixture"
                && installation.version == "1.2.3"
                && installation.build == "45"
                && installation.activationPolicy == .accessory
                && installation.urlSchemes == ["rasm-fix"]
                && installation.documentTypes?.map(\.role) == ["Editor"]
                && installation.documentTypes?.map(\.extensions) == [["rasm"]]
            #expect(matchesMetadata)

            struct Claim: Decodable, Equatable { let server: String; let scope: String }
            let claim = try installation.infoPlistValue(Claim.self, forKey: "AutomationServerClaim")
            let intents = try installation.appIntents
            let matchesDetails =
                claim == Claim(server: "fixture", scope: "all")
                && intents.map(\.identifier) == ["run", "inspect"]
                && intents.first?.title == "Run"
            #expect(matchesDetails)

            let mismatch = NSPredicate(format: "%K == %@", NSMetadataItemCFBundleIdentifierKey, "com.other.app")
            let error = #expect(throws: DomainError<ApplicationReason>.self) {
                try Installation(at: bundle, matching: mismatch)
            }
            let outsideScope = error?.reason == .outsideScope
            #expect(outsideScope)
        }
    }

    @Test
    func throwsAbsentWhenBundleHasNoInfoPlist() throws {
        try withTemporaryBundle { _ in
        } verify: { bundle in
            let error = #expect(throws: DomainError<ApplicationReason>.self) {
                try Installation(at: bundle)
            }
            let absent = error?.reason == .absent
            #expect(absent)
        }
    }
}
