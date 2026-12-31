internal import AppKit
internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Claim: Decodable, Equatable {
    let server: String
    let scope: String
}

private func write(_ plist: [String: Any], to file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: file)
}

private func application(_ name: String, _ plist: [String: Any] = [:], in folder: URL, information: String = "Contents/Info.plist") throws -> URL {
    let bundle = folder.appending(component: "\(name).app", directoryHint: .isDirectory)
    try write(["CFBundleIdentifier": "com.example.\(name.lowercased())", "CFBundlePackageType": "APPL"].merging(plist) { _, stated in stated }, to: bundle.appending(path: information))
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
        let extracts = [
            ("Resources/Metadata.appintents/extract.actionsdata", #"{"actions":{"run":{"identifier":"run","title":{"key":"Run"},"openAppWhenRun":true,"parameters":[]}}}"#),
            ("Resources/Metadata.appintents/extract.packagedata", #"{"includes":["9HelperKit"]}"#),
            ("Frameworks/HelperKit.framework/Resources/Metadata.appintents/extract.actionsdata", #"{"actions":{"inspect":{"identifier":"inspect","openAppWhenRun":false,"parameters":[]}}}"#)
        ]
        try extracts.forEach { path, text in
            let file = bundle.appending(component: "Contents").appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let installation = try Installation(at: bundle)
        expectNoDifference([installation.identifier, installation.name, installation.version, installation.build], ["com.example.fixture", "Fixture", "1.2.3", "45"])
        expectNoDifference(installation.activationPolicy, .accessory)
        expectNoDifference(installation.urlSchemes, ["fix"])
        expectNoDifference(installation.documentTypes, [.init(role: "Editor", extensions: ["fix"])])
        let intents = try installation.appIntents
        expectNoDifference(intents.map(\.identifier), ["run", "inspect"])
        expectNoDifference(intents.map(\.title), ["Run", nil])
        expectNoDifference(intents.map(\.openAppWhenRun), [true, false])
        expectNoDifference(try installation.infoPlistValue(Claim.self, forKey: "ServerClaim"), Claim(server: "fixture", scope: "all"))
    }

    @Test func readsAnApplicationWrappedForAnotherDevice() throws {
        let bundle = try TemporaryFolder.current.url.appending(component: "Reader.app")
        let wrapped = try application("Reader", in: bundle.appending(component: "Wrapper"), information: "Info.plist")
        try FileManager.default.createSymbolicLink(at: bundle.appending(component: "WrappedBundle"), withDestinationURL: wrapped)
        expectNoDifference(try Installation(at: bundle).identifier, "com.example.reader")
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

    @Test func aMetadataSummaryReadsNoIntentsAndADetailDoes() async throws {
        let installation = try Installation(at: application("Meta", in: TemporaryFolder.current.url))
        #expect(try await installation.metadata(includingAppIntents: false).appIntents == nil)
        #expect(try await installation.metadata(includingAppIntents: true).appIntents == .success([]))
    }

    // --- [REPLACEMENT]

    @Test(arguments: ["Contents/Info.plist", "Contents/Resources/InfoPlist.strings"]) func aFileReplacedAtItsOldDateIsReadAgain(path: String) throws {
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        let bundle = try application("Fresh", in: TemporaryFolder.current.url)
        let file = bundle.appending(path: path)
        func name(_ name: String) throws {
            try write(["CFBundleIdentifier": "com.example.fresh", "CFBundlePackageType": "APPL", "CFBundleDisplayName": name], to: file)
            try FileManager.default.setAttributes([.modificationDate: stamped], ofItemAtPath: file.path(percentEncoded: false))
        }
        try name("Original")
        let held = try Installation(at: bundle)
        expectNoDifference(held.name, "Original")
        #expect(held.isCurrent)
        try name("Replaced")
        #expect(!held.isCurrent)
        expectNoDifference(try Installation(at: bundle).name, "Replaced")
    }

    @Test func aBundleReplacedSinceItWasReadHasNoMetadata() async throws {
        let bundle = try application("Fresh", in: TemporaryFolder.current.url)
        let held = try Installation(at: bundle)
        try write(["CFBundleIdentifier": "com.example.replaced", "CFBundlePackageType": "APPL"], to: bundle.appending(path: "Contents/Info.plist"))
        await #expect(throws: ApplicationError.absent) { try await held.metadata() }
    }

    // --- [LISTING]

    @Test(.timeLimit(.minutes(1)), arguments: [nil, "Coffee"]) func aFolderListsEachCopyOnceUnderEveryNameThatReachesIt(name: String?) async throws {
        let folder = try TemporaryFolder.current.url
        let coffee = try application("Coffee", in: folder)
        let copy = try application("Coffee", in: folder.appending(component: "Older"))
        try FileManager.default.createSymbolicLink(at: folder.appending(component: "Coffee Link.app"), withDestinationURL: coffee)
        let listing = try await Installation.listing(named: name, in: .directories([folder]), includingRunningApplications: false)
        expectNoDifference(Set(listing.installations.map(\.url)), Set([coffee, copy].map(Installation.resolvedDirectory)))
        expectNoDifference(listing.installations.count, 2)
        let opening = await Installation.search(named: name, in: .directories([folder]), configuration: .init(includesRunningApplications: false)).first { _ in true }
        expectNoDifference(opening.map { Set($0.installations) }, Set(listing.installations))
    }

    @Test func aFolderThatCannotBeReadLeavesItsNeighborListed() async throws {
        let folder = try TemporaryFolder.current.url
        let readable = try application("Readable", in: folder)
        let closed = folder.appending(component: "Closed", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path(percentEncoded: false)) }
        let found = await Installation.applicationsOnDisk(in: [folder])
        expectNoDifference(found.compactMap { entry in entry[case: \.success]?.lastPathComponent }, [readable.lastPathComponent])
        expectNoDifference(found.compactMap { entry in entry[case: \.failure]?.url?.lastPathComponent }, ["Closed"])
    }

    // --- [WATCHING]

    @Test(.timeLimit(.minutes(1))) func aWatchOpensWithACompleteListingAndEndsWithItsReader() async {
        let configuration = Installation.SearchConfiguration(includesRunningApplications: false)
        let opening = await Installation.search(in: .directories([]), configuration: configuration).first { _ in true }
        expectNoDifference(opening, Installation.Listing(installations: [], unreadable: []))
        let watch = await Installation.search(in: .directories([]), configuration: configuration)
        let reading = Task { await watch.reduce(into: 0) { count, _ in count += 1 } }
        reading.cancel()
        let deliveries = await reading.value
        #expect(deliveries <= 1)
    }
}
