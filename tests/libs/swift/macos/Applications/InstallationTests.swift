import AppKit
import CasePathsCore
import CustomDump
import Foundation
import TestSupport
import Testing

@testable import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Claim: Codable, Equatable {
    let server: String
    let scope: String
}

private struct Facts: Equatable {
    let identifier: String
    let name: String
    let version: String?
    let build: String?
    let policy: NSApplication.ActivationPolicy
    let schemes: [String]?
    let extensions: [[String]]?
    let intents: [String]
    let title: String?
}

private func write(_ plist: [String: Any], to file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: file)
}

private func application(_ name: String, _ plist: [String: Any] = [:], in folder: URL, information: [String] = ["Contents", "Info.plist"]) throws -> URL {
    let bundle = folder.appending(component: "\(name).app", directoryHint: .isDirectory)
    try write(
        ["CFBundleIdentifier": "com.example.\(name.lowercased())", "CFBundlePackageType": "APPL"].merging(plist) { _, stated in stated },
        to: information.reduce(bundle) { joined, next in joined.appending(component: next) })
    return bundle
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct InstallationTests {

    // --- [READING]

    @Test func readsWhatABundleStates() throws {
        let types: [[String: Any]] = [["UTTypeIdentifier": "com.example.doc", "UTTypeTagSpecification": ["public.filename-extension": ["FIX", "fix"]]]]
        let bundle = try application(
            "Fixture",
            [
                "CFBundleName": "Fixture", "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45", "LSUIElement": true, "ServerClaim": ["server": "fixture", "scope": "all"],
                "CFBundleURLTypes": [["CFBundleURLSchemes": ["fix", "fix"]]], "CFBundleDocumentTypes": [["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["com.example.doc"]]],
                "UTExportedTypeDeclarations": types
            ], in: TemporaryFolder.current.url)
        let intents: [([String], String)] = [
            (["Resources", "Metadata.appintents", "extract.actionsdata"], #"{"actions":{"run":{"identifier":"run","title":{"key":"Run"},"openAppWhenRun":true,"parameters":[]}}}"#),
            (["Resources", "Metadata.appintents", "extract.packagedata"], #"{"includes":["9HelperKit"]}"#),
            (
                ["Frameworks", "HelperKit.framework", "Resources", "Metadata.appintents", "extract.actionsdata"],
                #"{"actions":{"inspect":{"identifier":"inspect","openAppWhenRun":false,"parameters":[]}}}"#
            )
        ]
        try intents.forEach { path, text in
            let file = path.reduce(bundle.appending(component: "Contents")) { joined, next in joined.appending(component: next) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let installation = try Installation(at: bundle)
        let facts = try Facts(
            identifier: installation.identifier, name: installation.name, version: installation.version, build: installation.build, policy: installation.activationPolicy,
            schemes: installation.urlSchemes, extensions: installation.documentTypes?.map(\.extensions), intents: installation.appIntents.map(\.identifier), title: installation.appIntents.first?.title
        )
        expectNoDifference(
            facts,
            Facts(
                identifier: "com.example.fixture", name: "Fixture", version: "1.2.3", build: "45", policy: .accessory, schemes: ["fix"], extensions: [["fix"]], intents: ["run", "inspect"],
                title: "Run"))
        expectNoDifference(try installation.infoPlistValue(Claim.self, forKey: "ServerClaim"), Claim(server: "fixture", scope: "all"))
    }

    @Test func readsAnApplicationWrappedForAnotherDevice() throws {
        let folder = try TemporaryFolder.current.url
        let wrapped = try application("Reader", in: folder.appending(component: "Reader.app").appending(component: "Wrapper"), information: ["Info.plist"])
        try FileManager.default.createSymbolicLink(at: folder.appending(component: "Reader.app").appending(component: "WrappedBundle"), withDestinationURL: wrapped)
        expectNoDifference(try Installation(at: folder.appending(component: "Reader.app")).identifier, "com.example.reader")
    }

    @Test(arguments: [("café", true), ("CAFE", true), ("Coffee.app", true), ("tea", false)]) func findsAnApplicationByItsNameOrItsFile(text: String, found: Bool) throws {
        let bundle = try application("Coffee", ["CFBundleDisplayName": "Café"], in: TemporaryFolder.current.url)
        #expect(try Installation(at: bundle).isNamed(text) == found)
    }

    @Test func refusesABundleWithoutAnInfoPlist() throws {
        let bundle = try TemporaryFolder.current.url.appending(component: "Empty.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle.appending(component: "Contents"), withIntermediateDirectories: true)
        #expect(throws: ApplicationError.absent) { try Installation(at: bundle) }
    }

    // --- [LISTING]

    @Test(.timeLimit(.minutes(1)), arguments: [nil, "Coffee"]) func listsTheApplicationOfAFolderAskedForByNameOrNot(name: String?) async throws {
        let folder = try TemporaryFolder.current.url
        let bundle = try application("Coffee", in: folder)
        let listing = await Installation.search(named: name, in: .directories([folder]), configuration: .init(includesRunningApplications: false)).first { _ in true }
        expectNoDifference(listing?.installations.map(\.url.lastPathComponent), [bundle.lastPathComponent])
    }

    @Test func namesTheFolderASearchCannotRead() async throws {
        let folder = try TemporaryFolder.current.url
        let readable = try application("Readable", in: folder)
        let closed = folder.appending(component: "Closed", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path(percentEncoded: false)) }
        let found = await Installation.applicationsOnDisk(in: [folder])
        expectNoDifference(found.compactMap { entry in try? entry.get().lastPathComponent }, [readable.lastPathComponent])
        expectNoDifference(found.compactMap { entry in entry[case: \.failure]?.url?.lastPathComponent }, ["Closed"])
    }
}
