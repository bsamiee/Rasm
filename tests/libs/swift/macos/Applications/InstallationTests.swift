internal import AppIntents
internal import AppKit
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Files
internal import Fixtures
internal import Foundation
internal import MachO
internal import System
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Claim: Decodable, Equatable {
    let server: String
    let scope: String
}

private let invalidations: [FileEvent.Flags] = [.itemXattrMod, .itemInodeMetaMod, [.itemIsDir, .itemCreated, .itemRemoved]]

func write(_ bytes: Data, to file: URL, at date: Date = .testEpoch) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))
}

private func write(_ plist: [String: Any], to file: URL) throws { try write(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), to: file) }

private func write(actions: String, package: String? = nil, in owner: URL) throws {
    let extract = owner.appending(path: "Resources/Metadata.appintents/extract")
    let files = ["actionsdata": actions, "packagedata": package].compactMapValues(\.self)
    try files.forEach { kind, contents in try write(Data(contents.utf8), to: extract.appendingPathExtension(kind)) }
}

func application(_ name: String, _ plist: [String: Any] = [:], in folder: URL, information: String = "Contents/Info.plist") throws -> URL {
    let bundle = folder.appending(component: "\(name).app", directoryHint: .isDirectory)
    try write(["CFBundleIdentifier": "com.example.\(name.lowercased())", "CFBundlePackageType": "APPL"].merging(plist) { _, stated in stated }, to: bundle.appending(path: information))
    return bundle
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct InstallationTests {

    private let root: URL

    init() throws { root = try TemporaryFolder.current.url.resolvingSymlinksInPath() }

    // --- [READING]

    @Test func readsWhatABundleStates() async throws {
        let types: [[String: Any]] = [["UTTypeIdentifier": "com.example.doc", "UTTypeTagSpecification": ["public.filename-extension": ["FIX", "fix"]]]]
        let bundle = try application(
            "Fixture",
            [
                "CFBundleName": "Fixture", "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45", "LSUIElement": true, "ServerClaim": ["server": "fixture", "scope": "all"],
                "CFBundleURLTypes": [["CFBundleURLSchemes": ["fix", "fix"]]], "CFBundleDocumentTypes": [["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["com.example.doc"]]],
                "UTExportedTypeDeclarations": types
            ], in: root)
        let installation = try Installation(at: bundle)
        expectNoDifference([installation.identifier, installation.name, installation.version, installation.build], ["com.example.fixture", "Fixture", "1.2.3", "45"])
        expectNoDifference(installation.activationPolicy, .accessory)
        expectNoDifference(installation.urlSchemes, ["fix"])
        expectNoDifference(installation.documentTypes, [.init(role: .known(.editor), extensions: ["fix"])])
        expectNoDifference(try installation.infoPlistValue(Claim.self, forKey: "ServerClaim"), Claim(server: "fixture", scope: "all"))
        expectNoDifference(try installation.infoPlistValue(Claim.self, forKey: "Missing"), nil)
        #expect(try await installation.metadata(includingAppIntents: false).appIntents == nil)
        #expect(try await installation.metadata().appIntents == .success([]))
    }

    @Test func anExplicitNonOpeningRoleDiffersFromAnOmittedRole() throws {
        let entries = [["CFBundleTypeRole": "None"], [:]]
        let bundle = try application("Fixture", ["CFBundleDocumentTypes": entries], in: root)
        expectNoDifference(try Installation(at: bundle).documentTypes?.map(\.role), [.known(.unassigned), nil])
    }

    @Test func theWholeDeclarationAndItsUnknownDocumentRolesSurviveAReplacement() throws {
        struct Declaration: Decodable {
            let server: Claim
            let ports: [Int]
        }
        let types: [[String: Any]] = [["CFBundleTypeRole": "Future", "CFBundleTypeExtensions": ["TXT"]]]
        let bundle = try application("Fixture", ["server": ["server": "original", "scope": "user"], "ports": [901, 902], "CFBundleDocumentTypes": types], in: root)
        let copy = try Installation(at: bundle)
        _ = try application("Fixture", ["ports": [903]], in: root)
        let declaration = try #require(try copy.infoPlistValue(Declaration.self))
        expectNoDifference(declaration.server.server, "original")
        expectNoDifference(declaration.ports, [901, 902])
        expectNoDifference(copy.documentTypes, [.init(role: .unknown("Future"), extensions: ["txt"])])
        #expect(!copy.isCurrent)
    }

    @Test func intentOwnersAreTraversedOnceAndEachExtensionFindsItsOwnFramework() async throws {
        let bundle = try application("Studio", in: root)
        let contents = bundle.appending(component: "Contents")
        let plugin = contents.appending(path: "PlugIns/Export.appex/Contents")
        let helper = contents.appending(path: "Frameworks/HelperKit.framework")
        let framework = "Frameworks/Local.framework"
        try write(["CFBundleIdentifier": "com.example.export", "CFBundlePackageType": "XPC!"], to: plugin.appending(component: "Info.plist"))
        let mode = IntentModes.foreground(.immediate).rawValue
        try write(actions: #"{"actions":{"run":{"identifier":"run","title":{"key":"Run"},"openAppWhenRun":true}}}"#, package: #"{"includes":["9HelperKit","9HelperKit","9Short"]}"#, in: contents)
        try write(actions: #"{"actions":{"export":{"identifier":"export"}},"includes":["5Local"]}"#, in: plugin)
        try write(actions: #"{"actions":{"inspect":{"identifier":"inspect","openAppWhenRun":false,"supportedModes":\#(mode)}}}"#, package: #"{"includes":["9HelperKit"]}"#, in: helper)
        try write(actions: #"{"actions":{"save":{"identifier":"save","parameters":[{"name":"file","isOptional":false}]}}}"#, in: plugin.appending(path: framework))
        try write(actions: #"{"actions":{"other":{"identifier":"other"}}}"#, in: contents.appending(path: framework))
        try write(actions: #"{"actions":{"short":{"identifier":"short"}}}"#, in: contents.appending(path: "Frameworks/Short.framework"))
        let installation = try Installation(at: bundle)
        let summary = try await installation.metadata(includingAppIntents: false)
        let detail = try await installation.metadata()
        #expect(summary.appIntents == nil)
        let intents = try #require(detail.appIntents).get()
        expectNoDifference(
            intents,
            [
                .init(identifier: "run", title: "Run", openAppWhenRun: true, supportedModes: nil, parameters: []),
                .init(identifier: "export", title: nil, openAppWhenRun: nil, supportedModes: nil, parameters: []),
                .init(identifier: "inspect", title: nil, openAppWhenRun: false, supportedModes: [.immediate], parameters: []),
                .init(identifier: "save", title: nil, openAppWhenRun: nil, supportedModes: nil, parameters: [.init(name: "file", isOptional: false)])
            ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try [summary, detail].map(encoder.encode)
        try FileManager.default.removeItem(at: bundle)
        expectNoDifference(try [summary, detail].map(encoder.encode), encoded)
    }

    @Test func aMalformedExtractAffectsOnlyTheDetailedIntentField() async throws {
        let bundle = try application("Broken", in: root)
        try write(actions: "{", in: bundle.appending(component: "Contents"))
        let installation = try Installation(at: bundle)
        let summary = try await installation.metadata(includingAppIntents: false)
        let detail = try await installation.metadata()
        #expect(summary.appIntents == nil)
        #expect(detail.scriptable[case: \.failure] == nil)
        let failure = try #require(detail.appIntents?[case: \.failure])
        #expect(failure.is(\.foundation))
        let wire = try JSONValue(encoding: detail)
        expectNoDifference(wire["appIntents"], nil)
        expectNoDifference(wire["unreadable"]?[case: \.array]?.count, 1)
    }

    @Test func findsAnApplicationByItsNameOrItsFile() throws {
        let coffee = try Installation(at: application("Coffee", ["CFBundleDisplayName": "Café"], in: root))
        expectNoDifference(["café", "CAFE", "Coffee.app", "tea"].filter(coffee.isNamed), ["café", "CAFE", "Coffee.app"])
    }

    @Test func refusesABundleWithoutAnInfoPlist() throws {
        let bundle = root.appending(component: "Empty.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle.appending(component: "Contents"), withIntermediateDirectories: true)
        #expect(throws: ApplicationError.absent) { try Installation(at: bundle) }
    }

    // --- [REPLACEMENT]

    @Test func aChangeAtEitherEndOfTheBundlePathInvalidatesOnlyThatCopy() throws {
        let copy = try Installation(at: application("Reader", in: root))
        let path = try copy.url.localPath
        let parent = path.removingLastComponent()
        #expect(copy.canReuse(after: [parent.appending("Reader.app.old")]))
        #expect(!copy.canReuse(after: [parent]))
        #expect(!copy.canReuse(after: [path]))
        #expect(!copy.canReuse(after: [path.appending("Contents/Info.plist")]))
    }

    @Test func filteringPreservesOnlySelectedRevisionsAndEncodingOmitsThem() throws {
        let copies = try ["Reader", "Writer"].map { name in try Installation(at: application(name, in: root)) }
        let listing = Installation.Listing(installations: copies, unreadable: [], refreshes: [copies[0].url: 8, copies[1].url: 11])
        let selected = listing.filter { $0.name == "Writer" }
        expectNoDifference(selected.refreshes, [copies[1].url: 11])
        let wire = try #require(JSONValue(encoding: selected)[case: \.object])
        #expect(Set(wire.keys) == ["installations", "unreadable"])
        expectNoDifference(wire["installations"]?[case: \.array]?.map { $0["name"] }, [.string("Writer")])
        expectNoDifference(wire["unreadable"], .array([]))
    }

    @Test(arguments: [("Contents/Info.plist", "com.example.Replaced"), ("Contents/Resources/InfoPlist.strings", "com.example.fresh")]) func aFileReplacedAtItsOldDateIsReadAgain(
        path: String, identifier: String
    ) async throws {
        let bundle = try application("Fresh", in: root)
        let file = bundle.appending(path: path)
        func name(_ name: String) throws { try write(["CFBundleIdentifier": "com.example.\(name)", "CFBundlePackageType": "APPL", "CFBundleDisplayName": name], to: file) }
        try name("Original")
        let cached = try #require(Bundle(url: bundle))
        defer { extendLifetime(cached) }
        let held = try Installation(at: bundle)
        expectNoDifference(held.name, "Original")
        #expect(held.isCurrent)
        try name("Replaced")
        #expect(!held.isCurrent)
        await #expect(throws: ApplicationError.absent) { try await held.metadata() }
        let current = try Installation(at: bundle)
        expectNoDifference(current.name, "Replaced")
        expectNoDifference(current.identifier, identifier)
    }

    @Test func changingTheWrappedBundleChangesEverySelectedFileAtTheSameDates() async throws {
        let outer = root.appending(component: "Reader.app", directoryHint: .isDirectory)
        let link = outer.appending(component: "WrappedBundle")
        func select(_ name: String, build: String) throws -> Installation {
            let wrapped = try application(name, ["CFBundleVersion": build, "CFBundleExecutable": name], in: outer.appending(component: "Wrapper"), information: "Info.plist")
            try write(["CFBundleDisplayName": "Café " + name], to: wrapped.appending(component: "InfoPlist.strings"))
            try write(Data("#!/usr/bin/env bash\nexit 0\n".utf8), to: wrapped.appending(component: name))
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: wrapped)
            let selected = try Installation(at: outer)
            expectNoDifference(selected.url, outer.resolvingSymlinksInPath())
            expectNoDifference(selected.executable, wrapped.resolvingSymlinksInPath().appending(component: name))
            expectNoDifference(selected.architectures, nil)
            return selected
        }
        let original = try select("Reader", build: "1")
        try FileManager.default.removeItem(at: link)
        let replacement = try select("Writer", build: "2")
        expectNoDifference([original.identifier, original.name, original.build], ["com.example.reader", "Café Reader", "1"])
        expectNoDifference([replacement.identifier, replacement.name, replacement.build], ["com.example.writer", "Café Writer", "2"])
        #expect(!original.isCurrent)
        #expect(replacement.isCurrent)
        await #expect(throws: ApplicationError.absent) { try await original.metadata() }
        try FileManager.default.removeItem(at: link.appending(component: "Info.plist"))
        #expect(throws: ApplicationError.absent) { try Installation(at: outer) }
    }

    @Test func executableSlicesComeFromTheReplacementAtTheSameDate() throws {
        let bundle = try application("Editor", ["CFBundleExecutable": "Editor"], in: root)
        let file = bundle.appending(path: "Contents/MacOS/Editor")
        func install(_ cpu: cpu_type_t, _ subtype: cpu_subtype_t) throws -> Installation {
            let header = mach_header_64(magic: MH_MAGIC_64, cputype: cpu, cpusubtype: subtype, filetype: UInt32(MH_EXECUTE), ncmds: 0, sizeofcmds: 0, flags: 0, reserved: 0)
            try write(withUnsafeBytes(of: header) { bytes in unsafe Data(bytes) }, to: file)
            return try Installation(at: bundle)
        }
        let first = try install(CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64_ALL)
        let cached = try #require(Bundle(url: bundle))
        defer { extendLifetime(cached) }
        let second = try install(CPU_TYPE_X86_64, CPU_SUBTYPE_X86_64_ALL)
        #expect(!first.isCurrent)
        expectNoDifference(first.architectures, [CPU_TYPE_ARM64])
        expectNoDifference(second.architectures, [CPU_TYPE_X86_64])
    }

    @Test func aPreferredTableCanAppearAndExposeItsFallbackName() throws {
        let bundle = try application("Tools", ["CFBundleName": "Original", "CFBundleDevelopmentRegion": "en"], in: root)
        let resources = bundle.appending(path: "Contents/Resources")
        let old = resources.appending(path: "en.lproj/InfoPlist.strings")
        let preferred = resources.appending(component: "InfoPlist.strings")
        try write(["CFBundleDisplayName": "Earlier"], to: old)
        let original = try Installation(at: bundle)
        expectNoDifference(original.name, "Earlier")
        try write(["CFBundleDisplayName": "Café", "CFBundleName": "Fallback"], to: preferred)
        #expect(!original.isCurrent)
        expectNoDifference(try Installation(at: bundle).name, "Café")
        try write(["CFBundleName": "Fallback"], to: preferred)
        expectNoDifference(try Installation(at: bundle).name, "Fallback")
    }

    // --- [LISTING]

    @Test(arguments: [nil, "Coffee"]) @MainActor func folderIndexAndRunningCopiesAgreeWithTheFirstWatchDelivery(name: String?) async throws {
        let folder = root.appending(component: "Applications", directoryHint: .isDirectory)
        let coffee = try application("Coffee", in: folder)
        let copy = try application("Coffee", in: folder.appending(component: "Older"))
        let tea = try application("Tea", in: folder)
        let indexed = try application("CoffeeShop", in: root)
        let running = try application("CoffeeBar", in: root)
        let link = root.appending(component: "Link.app")
        let alias = root.appending(component: "Coffee.alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: coffee)
        try URL.writeBookmarkData(coffee.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        expectNoDifference(try Installation(at: alias).url, coffee)
        let once = ApplicationQuery(named: name, directories: [folder], indexed: { [alias, link, indexed] }, running: { [coffee, running] })
        once.gather()
        let listing = try await once.listing()
        let expected = [coffee, copy, indexed, running] + (name == nil ? [tea] : [])
        let additions = Recorded<URL>()
        let launches = Recorded<URL>()
        let live = ApplicationQuery(named: name, directories: [folder], indexed: { [alias, link] + additions.elements }, running: { [coffee] + launches.elements })
        var results = live.search().makeAsyncIterator()
        live.receive([:], needsRescan: true)
        additions.append(indexed)
        live.update([try indexed.localPath])
        launches.append(running)
        live.update([try running.localPath])
        live.gather()
        let opening = try await results.requireNext()
        expectNoDifference(Set(opening.installations), Set(listing.installations))
        [listing, opening].forEach { result in
            expectNoDifference(Set(result.installations.map(\.url)), Set(expected))
            expectNoDifference(result.installations.count, expected.count)
            #expect(result.unreadable.isEmpty)
            #expect(result.refreshes.isEmpty)
        }
    }

    @Test func findingCopiesIncludesUnregisteredBundlesAndRejectsStaleIdentifiers() async throws {
        let identifier = UUID().uuidString
        let known = try application("First", ["CFBundleIdentifier": identifier], in: root)
        let unknown = try application("Second", ["CFBundleIdentifier": identifier], in: root.appending(component: "Nested", directoryHint: .isDirectory))
        let stale = try application("Other", in: root)
        let listed = try await Installation.copies(ofBundleIdentifier: identifier, including: [known, known, stale], in: [root])
        expectNoDifference(Set(listed.installations.map(\.url)), [known, unknown])
        expectNoDifference(listed.installations.count, 2)
    }

    @Test func aFolderRefusalLeavesTheReadableNeighborListed() async throws {
        let readable = try application("Readable", in: root)
        let closed = root.appending(component: "Closed", directoryHint: .isDirectory)
        let failure = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue)
        let entries = await Installation.applicationsOnDisk(in: [root]) { folder, refused in
            #expect(refused(closed, failure))
            return FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentTypeKey], options: [.skipsPackageDescendants])
        }
        expectNoDifference(entries.compactMap { $0[case: \.success]?.resolvingSymlinksInPath() }, [readable])
        expectNoDifference(entries.compactMap { $0[case: \.failure] }, [.init(url: closed, failure: .foundation(failure))])
    }

    @Test @MainActor func aRefusedIndexStillListsTheReadableFolder() async throws {
        let readable = try application("Readable", in: root)
        let query = ApplicationQuery(directories: [root], indexed: { [] }, running: { [] })
        query.gather(started: false)
        let result = try await query.listing()
        expectNoDifference(result.installations.map(\.url), [readable])
        expectNoDifference(result.unreadable, [.init(url: nil, failure: .refused)])
    }

    @Test(arguments: ["", "2bad", "over:ride", "http://example.org"]) func anInvalidSchemeNeverSelectsAnotherHandler(_ scheme: String) async {
        await #expect(throws: ApplicationError.invalidData) { try await Installation.opening(.urlScheme(scheme)) }
    }

    @Test func thePreferredAliasPrecedesRankedHandlersAndAnUnreadableDefaultIsNeverReplaced() async throws {
        let preferred = try application("Preferred", in: root)
        let first = try application("First", in: root)
        let last = try application("Last", in: root)
        let alias = root.appending(component: "Preferred.alias")
        try URL.writeBookmarkData(preferred.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let handlers = try await Installation.openers(preferring: alias, among: [last, first, preferred, alias])
        expectNoDifference(handlers.defaultURL, preferred)
        expectNoDifference(handlers.listing.installations.map(\.url), [preferred, last, first])
        try FileManager.default.removeItem(at: preferred.appending(path: "Contents/Info.plist"))
        let unavailable = try await Installation.openers(preferring: alias, among: [last, first])
        expectNoDifference(unavailable.defaultURL, preferred)
        expectNoDifference(unavailable.listing.installations.map(\.url), [last, first])
        expectNoDifference(unavailable.listing.unreadable, [.init(url: preferred, failure: .absent)])
    }

    // --- [WATCHING]

    @Test(arguments: [true, false]) @MainActor func aWatchWithNoFoldersEndsWithItsReader(includesRunning: Bool) async throws {
        let running = try application("Running", in: root)
        let query = ApplicationQuery(directories: [], indexed: { [] }, running: { includesRunning ? [running] : [] })
        let watch = query.search()
        query.gather()
        let (first, end) = await Task {
            var listings = watch.makeAsyncIterator()
            let opening = await listings.next(isolation: #isolation)
            Task.cancelCurrent()
            return (opening, await listings.next(isolation: #isolation))
        }.value
        expectNoDifference(first, Installation.Listing(installations: includesRunning ? [try Installation(at: running)] : [], unreadable: []))
        expectNoDifference(end, nil)
    }

    @Test(arguments: invalidations) @MainActor func mergedEventsAndRunningChangesPreserveOnlyAffectedRevisions(flags: FileEvent.Flags) async throws {
        let folder = root.appending(component: "Library", directoryHint: .isDirectory)
        let first = try application("First", in: folder)
        let second = try application("Second", in: folder)
        let other = try application("Other", in: root)
        let path = try first.localPath
        let running = Recorded<URL>()
        let reads = AsyncStream<Void>.makeStream()
        var started = reads.stream.makeAsyncIterator()
        let query = ApplicationQuery(
            directories: [folder],
            indexed: {
                reads.continuation.yield()
                return []
            }, running: { running.elements })
        var results = query.search(bufferCapacity: 1).makeAsyncIterator()
        query.gather()
        let initial = try await results.requireNext()
        _ = await started.next(isolation: #isolation)
        expectNoDifference(Set(initial.installations.map(\.url)), [first, second])
        #expect(initial.refreshes.isEmpty)
        query.receive([path: flags])
        _ = await started.next(isolation: #isolation)
        running.append(other)
        query.update([try other.localPath])
        _ = await started.next(isolation: #isolation)
        query.update([])
        _ = await started.next(isolation: #isolation)
        let joined = try await results.requireNext()
        expectNoDifference(Set(joined.installations.map(\.url)), [first, second, other])
        let revision = try #require(joined.refreshes[first])
        expectNoDifference(Set(joined.refreshes.keys), [first, other])
        query.update([path])
        let changed = try await results.requireNext()
        let newer = try #require(changed.refreshes[first])
        #expect(newer > revision)
        expectNoDifference(changed.refreshes[second], nil)
        expectNoDifference(changed.refreshes[other], joined.refreshes[other])
    }

    @Test @MainActor func losingTheWatchRefreshesEveryCopyOnceAndThenRechecksTheEvidenceOnEachWake() async throws {
        let steady = try application("Reader", in: root)
        let changed = try application("Writer", ["CFBundleVersion": "1"], in: root)
        let query = ApplicationQuery(directories: [root], indexed: { [] }, running: { [] })
        var results = query.search().makeAsyncIterator()
        query.gather()
        let initial = try await results.requireNext()
        #expect(initial.refreshes.isEmpty)
        let failure = FileError.watchFailed([try root.localPath])
        query.receive(.failure(failure))
        let failed = try await results.requireNext()
        expectNoDifference(failed.unreadable, [.init(url: nil, failure: .file(failure))])
        expectNoDifference(Set(failed.refreshes.keys), [steady, changed])
        let refreshed = try #require(failed.refreshes[changed])
        _ = try application("Writer", ["CFBundleVersion": "2"], in: root)
        let added = try application("Viewer", in: root)
        query.update([])
        let found = try await results.requireNext()
        expectNoDifference(Set(found.installations.map(\.url)), [steady, changed, added])
        expectNoDifference(found.installations.first { $0.url == changed }?.build, "2")
        expectNoDifference(found.refreshes[steady], failed.refreshes[steady])
        let renewed = try #require(found.refreshes[changed])
        #expect(renewed > refreshed)
        expectNoDifference(found.refreshes[added], renewed)
        let remaining = found.filter { $0.url != changed }
        expectNoDifference(Set(remaining.refreshes.keys), [steady, added])
        expectNoDifference(remaining.unreadable, failed.unreadable)
    }

    @Test @MainActor func unknownExecutableStatusRequiresFreshReadsUntilAbsenceIsConfirmed() async throws {
        let unknown = try application("Unknown", ["CFBundleExecutable": "Unknown"], in: root)
        let absent = try application("Absent", ["CFBundleExecutable": "Absent"], in: root)
        let file = unknown.appending(path: "Contents/MacOS/Unknown")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: file)
        let query = ApplicationQuery(directories: [root], indexed: { [] }, running: { [] })
        var results = query.search().makeAsyncIterator()
        query.gather()
        let initial = try await results.requireNext()
        expectNoDifference(Set(initial.installations.map(\.url)), [unknown, absent])
        #expect(initial.refreshes.isEmpty)
        let other = try application("Other", in: root)
        let path = try other.localPath
        query.receive([path: [.itemIsDir, .itemCreated]])
        let added = try await results.requireNext()
        let first = try #require(added.refreshes[unknown])
        expectNoDifference(added.refreshes[absent], nil)
        try FileManager.default.removeItem(at: other)
        query.receive([path: [.itemIsDir, .itemRemoved]])
        let removed = try await results.requireNext()
        let second = try #require(removed.refreshes[unknown])
        #expect(second > first)
        expectNoDifference(removed.refreshes[absent], nil)
        try FileManager.default.removeItem(at: file)
        query.update([path])
        let repaired = try await results.requireNext()
        let confirmed = try #require(repaired.refreshes[unknown])
        #expect(confirmed > second)
        _ = try application("Other", in: root)
        query.receive([path: [.itemIsDir, .itemCreated]])
        let stable = try await results.requireNext()
        expectNoDifference(stable.refreshes[unknown], confirmed)
        expectNoDifference(stable.refreshes[absent], nil)
        expectNoDifference(stable.installations.first { $0.url == unknown }, try Installation(at: unknown))
    }

    @Test @MainActor func aRedirectRetiresThePreviousCopyAndAnInvalidPlistCanRecoverAtTheSameDate() async throws {
        let reader = try application("Reader", in: root)
        let writer = try application("Writer", in: root)
        let link = root.appending(component: "Selected.app")
        let path = try link.localPath
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: reader)
        let query = ApplicationQuery(directories: [], indexed: { [link] }, running: { [] })
        var results = query.search().makeAsyncIterator()
        query.gather()
        let first = try await results.requireNext()
        expectNoDifference(first.installations.map(\.url), [reader])
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: writer)
        query.receive([path: [.itemIsSymlink, .itemRemoved, .itemCreated]])
        let second = try await results.requireNext()
        expectNoDifference(second.installations.map(\.url), [writer])
        let revision = try #require(second.refreshes[writer])
        try write(["CFBundlePackageType": "APPL"], to: writer.appending(path: "Contents/Info.plist"))
        query.update([path])
        let missing = try await results.requireNext()
        #expect(missing.installations.isEmpty)
        #expect(missing.refreshes.isEmpty)
        expectNoDifference(missing.unreadable, [.init(url: writer, failure: .absent)])
        _ = try application("Writer", in: root)
        query.receive([:], needsRescan: true)
        let recovered = try await results.requireNext()
        expectNoDifference(recovered.installations.map(\.url), [writer])
        #expect(recovered.unreadable.isEmpty)
        let repaired = try #require(recovered.refreshes[writer])
        #expect(repaired > revision)
    }
}
