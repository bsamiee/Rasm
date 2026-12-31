internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Files

// --- [FIXTURES] ------------------------------------------------------------------------

private func names(in folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted() }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct URLTests {

    // --- [REPLACEMENT]

    @Test(arguments: [0o400, 0o600, 0o666], [URL.Durability.atomic, .ordered, .persisted, .persistedWithDirectory]) func aReplacementTakesItsPermissionsWhateverTheUmask(
        mode: CInterop.Mode, durability: URL.Durability
    ) throws {
        let file = try TemporaryFolder.current.url.appending(components: "nested", "record")
        try ["old", "new"].forEach { text in try file.writeAtomically(Data(text.utf8), permissions: FilePermissions(rawValue: mode), durability: durability) }
        expectNoDifference(try String(contentsOf: file, encoding: .utf8), "new")
        #expect(try file.localPath.stat().permissions == FilePermissions(rawValue: mode))
    }

    @Test(arguments: ["settings/record", "settings/absent/record", "chained"]) func aReplacementOfALinkWritesTheFileItNames(destination: String) throws {
        let folder = try TemporaryFolder.current.url
        let (link, chained) = (folder.appending(component: "link"), folder.appending(component: "chained"))
        let target = folder.appending(path: destination == "chained" ? "settings/record" : destination)
        try FileManager.default.createDirectory(at: folder.appending(component: "settings"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: chained.path(percentEncoded: false), withDestinationPath: "settings/record")
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: destination)
        try ["old", "new"].forEach { text in try link.writeAtomically(Data(text.utf8)) }
        expectNoDifference(try String(contentsOf: target, encoding: .utf8), "new")
        expectNoDifference(try FileManager.default.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false)), destination)
        expectNoDifference(try names(in: target.deletingLastPathComponent()), ["record"])
    }

    @Test func aLinkLeavingAnotherLinkedFolderReachesThePhysicalParent() throws {
        let folder = try TemporaryFolder.current.url
        let (parent, alias, link) = (folder.appending(component: "physical"), folder.appending(component: "alias"), folder.appending(component: "link"))
        try parent.appending(component: "child").createDirectory()
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent.appending(component: "child"))
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: alias.path(percentEncoded: false) + "/../record")
        try link.writeAtomically(Data("new".utf8))
        expectNoDifference(try String(contentsOf: parent.appending(component: "record"), encoding: .utf8), "new")
        expectNoDifference(try names(in: folder), ["alias", "link", "physical"])
    }

    // --- [REFUSALS]

    @Test(arguments: ["missing/", "missing/.", "missing/..", "/"]) func aDirectoryLinkCannotSupplyTheNameOfAFile(target: String) throws {
        let folder = try TemporaryFolder.current.url
        let link = folder.appending(component: "link")
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: target)
        let failure = #expect(throws: FileError.self) { try link.writeAtomically(Data("new".utf8)) }
        expectNoDifference(failure?[case: \.system]?.0, .isDirectory)
        expectNoDifference(try names(in: folder), ["link"])
        expectNoDifference(try FileManager.default.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false)), target)
    }

    @Test(
        arguments: [("link", .tooManySymbolicLinkLevels), ("file/../record", .notDirectory), ("folder", .isDirectory), ("absent/.", nil), ("absent/..", nil), ("absent/record/", nil)]
            as [(String, Errno?)]) func aNameNoFileCanTakeIsRefusedAndChangesNothing(name: String, code: Errno?) throws
    {
        let folder = try TemporaryFolder.current.url
        let root = folder.path(percentEncoded: false)
        try FileManager.default.createSymbolicLink(atPath: folder.appending(component: "link").path(percentEncoded: false), withDestinationPath: "link")
        try ["file", "folder/inside"].forEach { kept in try folder.appending(path: kept).writeAtomically(Data("kept".utf8)) }
        let failure = #expect(throws: FileError.self) { try URL(filePath: root + name).writeAtomically(Data("new".utf8)) }
        expectNoDifference(failure?[case: \.system]?.0, code)
        expectNoDifference(failure?.is(\.invalidPath), code == nil)
        expectNoDifference(try FileManager.default.subpathsOfDirectory(atPath: root).sorted(), ["file", "folder", "folder/inside", "link"])
        expectNoDifference(try String(contentsOf: folder.appending(component: "file"), encoding: .utf8), "kept")
    }

    @Test(arguments: [(.atomic, nil), (.ordered, nil), (.persisted, nil), (.persistedWithDirectory, .permissionDenied)] as [(URL.Durability, Errno?)]) func onlyAFlushOfTheFolderNeedsToReadIt(
        durability: URL.Durability, refusal: Errno?
    ) throws {
        let folder = try TemporaryFolder.current.url.appending(component: "unlisted")
        let file = folder.appending(component: "record")
        try file.writeAtomically(Data("old".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path(percentEncoded: false))
        defer { #expect(throws: Never.self) { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path(percentEncoded: false)) } }
        let failure = FileError.failure { () throws(FileError) in try file.writeAtomically(Data("new".utf8), durability: durability) }
        expectNoDifference(failure?[case: \.system]?.0, refusal)
        expectNoDifference(try String(contentsOf: file, encoding: .utf8), refusal == nil ? "new" : "old")
    }

    // --- [COMMIT]

    @Test(arguments: [(FileDescriptor.Flush.barrier, "old"), (.full, "new")]) func aFailedFlushIsReportedOnItsSideOfTheRename(failing: FileDescriptor.Flush, contents: String) throws {
        let folder = try TemporaryFolder.current.url.canonical()
        let file = folder.appending(component: "record")
        try file.writeAtomically(Data("old".utf8))
        var stage: FilePath?
        let failure = #expect(throws: FileError.self) {
            try file.writeAtomically(
                Data("new".utf8), durability: .persistedWithDirectory,
                synchronize: { descriptor, flush throws(Errno) in
                    stage = try flush == .barrier ? descriptor.path() : stage
                    try Errno.require(flush != failing, .ioError)
                })
        }
        let (temporary, path) = try (#require(stage), file.localPath)
        #expect(temporary != path)
        expectNoDifference(temporary.removingLastComponent(), path.removingLastComponent())
        expectNoDifference([failure?[case: \.system]?.at, failure?[case: \.replacementCommitted]?.0], contents == "old" ? [temporary, nil] : [nil, path])
        expectNoDifference(failure?[case: \.system]?.0 ?? failure?[case: \.replacementCommitted]?.1, .ioError)
        expectNoDifference(try String(contentsOf: file, encoding: .utf8), contents)
        expectNoDifference(try names(in: folder), ["record"])
    }

    @Test(arguments: [(true, "old", ["foreign", "new", "old"]), (false, "foreign", ["foreign", "old"])]) func aFileExchangedBeforeTheRenameIsNeitherReplacedNorRemoved(
        isStage: Bool, record: String, contents: [String]
    ) throws {
        let folder = try TemporaryFolder.current.path
        let (target, foreign) = (folder.appending("record"), folder.appending("foreign"))
        try Data("old".utf8).write(to: target.url)
        try Data("foreign".utf8).write(to: foreign.url)
        let failure = #expect(throws: FileError.self) {
            try target.url.writeAtomically(Data("new".utf8), synchronize: { stage, _ throws(Errno) in try foreign.rename(to: isStage ? stage.path() : target, options: .swap) })
        }
        expectNoDifference(failure?[case: \.system]?.0, .resourceBusy)
        expectNoDifference(failure?[case: \.system]?.at, try target.url.canonical().localPath)
        expectNoDifference(try String(contentsOf: target.url, encoding: .utf8), record)
        let left = try FileManager.default.contentsOfDirectory(at: folder.url(isDirectory: true), includingPropertiesForKeys: nil).map { url in try String(contentsOf: url, encoding: .utf8) }
        expectNoDifference(left.sorted(), contents)
    }

    @Test(arguments: [(nil, .fileExists, "other"), ("old", nil, "new")] as [(String?, Errno?, String)]) func aLinkInstalledAtTheRenameKeepsTheFileItNames(
        earlier: String?, refusal: Errno?, record: String
    ) throws {
        let folder = try TemporaryFolder.current.path
        let (target, other, link) = (folder.appending("record"), folder.appending("other"), folder.appending("link"))
        try Data("other".utf8).write(to: other.url)
        try earlier.map { text in Data(text.utf8) }?.write(to: target.url)
        try FileManager.default.createSymbolicLink(atPath: link.string, withDestinationPath: "other")
        let failure = FileError.failure { () throws(FileError) in
            try target.url.writeAtomically(
                Data("new".utf8), synchronize: { _, _ in },
                rename: { stage, name, directory, options throws(Errno) in
                    try link.rename(to: target)
                    try stage.rename(to: name, relativeTo: directory, options: options)
                })
        }
        expectNoDifference(failure?[case: \.system]?.0, refusal)
        expectNoDifference(try [other, target].map { path in try String(contentsOf: path.url, encoding: .utf8) }, ["other", record])
        expectNoDifference(try names(in: folder.url(isDirectory: true)), ["other", "record"])
    }

    // --- [SCOPES]

    @Test func aTemporaryDirectoryGoesWithItsContentsAfterAFailure() async throws {
        let root = try TemporaryFolder.current.url
        await #expect(throws: Refusal()) {
            try await root.withTemporaryDirectory(prefix: "sandbox") { folder in
                #expect(folder.lastPathComponent.hasPrefix("sandbox-"))
                #expect(try folder.status()?.permissions == .ownerReadWriteExecute)
                try Data([42]).write(to: folder.appending(component: "payload"))
                throw Refusal()
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) == [])
    }

    @Test(arguments: [(.success(7), [false]), (.failure(.cancelled), [true, false])] as [(Result<Int, FileError>, [Bool])]) func aTemporaryDirectoryThatStaysIsReportedAfterTheFailureOfItsBody(
        outcome: Result<Int, FileError>, cancelled: [Bool]
    ) async throws {
        let parent = try TemporaryFolder.current.url.appending(component: "parent")
        let path = parent.path(percentEncoded: false)
        defer { #expect(throws: Never.self) { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) } }
        let failure = await #expect(throws: FileError.self) {
            try await parent.withTemporaryDirectory { _ async throws(FileError) in
                try FileError.catching(at: parent.localPath) { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path) }
                return try outcome.get()
            }
        }
        expectNoDifference(failure?.errors.map { error in error.is(\.cancelled) }, cancelled)
    }

    // --- [ENTRIES]

    @Test func aListingGivesEachEntryItsOwnUnfollowedStatus() throws {
        let folder = try TemporaryFolder.current.url
        let (file, absent) = (folder.appending(component: "file"), folder.appending(component: "absent"))
        try [file, folder.appending(components: "nested", "inner")].forEach { url in try url.writeAtomically(Data()) }
        try FileManager.default.createSymbolicLink(at: folder.appending(component: "link"), withDestinationURL: file)
        let shallow = try folder.entries().map { entry in (entry.url.lastPathComponent, try entry.status.get()?.type) }
        expectNoDifference(Dictionary(uniqueKeysWithValues: shallow), ["file": .regular, "link": .symbolicLink, "nested": .directory])
        expectNoDifference(folder.entries(descending: true) { url in url.lastPathComponent != "file" }.map(\.url.lastPathComponent).sorted(), ["inner", "link", "nested"])
        expectNoDifference(try folder.entries(among: [file, absent]).map { entry in try entry.status.get()?.type }, [.regular, nil])
        #expect(absent.entries().isEmpty)
    }

    // --- [VERSIONS]

    @Test func readingAFileKeepsItsContentVersionAndAStatusChangeEndsIt() throws {
        let original = try TemporaryFolder.current.path.stat()
        var (accessed, changed) = (original, original)
        accessed.st_atim.tv_sec += 1
        changed.st_ctim.tv_sec += 1
        #expect(accessed.contentVersion == original.contentVersion)
        #expect(changed.contentVersion != original.contentVersion)
        #expect(changed.revision == original.revision)
    }
}
