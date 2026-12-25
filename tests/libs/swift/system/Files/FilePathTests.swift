internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct FilePathTests {
    @Test func leavesOutTheExtendedAttributesItsFilterNames() async throws {
        let folder = try TemporaryFolder.current.path
        let (source, copy) = (folder.appending("source"), folder.appending("copy"))
        try Data("text".utf8).write(to: source.url)
        let file = try FileDescriptor.open(source, .readOnly)
        try file.closeAfter { try ["user.kept", "user.left"].forEach { name in try file.setExtendedAttribute(name, to: Data("value".utf8)) } }
        try await source.copy(to: copy, options: [.data, .extendedAttributes], ignoringExtendedAttributes: { name in name == "user.left" })
        let copied = try FileDescriptor.open(copy, .readOnly)
        expectNoDifference(try copied.closeAfter { try copied.extendedAttributeNames().filter { name in name.hasPrefix("user.") } }, ["user.kept"])
        expectNoDifference(try String(contentsOf: copy.url, encoding: .utf8), "text")
    }

    @Test func aTreeCopiedTwiceArrivesAtItsDestinationBothTimes() async throws {
        let folder = try TemporaryFolder.current.path
        let (source, copy) = (folder.appending("source"), folder.appending("copy"))
        try FileManager.default.createDirectory(at: source.appending("inner").url, withIntermediateDirectories: true)
        try Data("text".utf8).write(to: source.appending("inner/file").url)
        try await source.copy(to: copy, options: [.data, .recursive])
        try await source.copy(to: copy, options: [.data, .recursive])
        expectNoDifference(try FileManager.default.subpathsOfDirectory(atPath: copy.string).sorted(), ["inner", "inner/file"])
    }

    @Test(arguments: ["source", "source/inner", "source/absent/copy", "link/copy"]) func refusesToCopyATreeIntoItself(destination: String) async throws {
        let folder = try TemporaryFolder.current.path
        let source = folder.appending("source")
        try FileManager.default.createDirectory(at: source.appending("inner").url, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.appending("link").string, withDestinationPath: "source/inner")
        let before = try FileManager.default.subpathsOfDirectory(atPath: source.string).sorted()
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: folder.appending(destination), options: [.data, .recursive]) }
        expectNoDifference(failure?[case: \.system]?.0, .invalidArgument)
        expectNoDifference(try FileManager.default.subpathsOfDirectory(atPath: source.string).sorted(), before)
    }

    @Test(arguments: [(FilePath.CopyOptions.data, 8), ([.data, .noFollowSource], 4), (.stat, 0)] as [(FilePath.CopyOptions, UInt64)]) func countsWhatATreeCopiesWithoutTheFoldersInIt(
        options: FilePath.CopyOptions, bytes: UInt64
    ) async throws {
        let folder = try TemporaryFolder.current.path
        let source = folder.appending("source")
        try FileManager.default.createDirectory(at: source.appending("inner").url, withIntermediateDirectories: true)
        try Data("text".utf8).write(to: source.appending("inner/file").url)
        try Data().write(to: source.appending("empty").url)
        try FileManager.default.createSymbolicLink(atPath: source.appending("link").string, withDestinationPath: "inner/file")
        let progress = ProgressManager(totalCount: 1)
        try await source.copy(to: folder.appending("copy"), options: options.union(.recursive), subprogress: progress.subprogress(assigningCount: 1))
        expectNoDifference(progress.summary(of: \.totalByteCount), bytes)
        expectNoDifference(progress.summary(of: \.totalFileCount), 3)
        expectNoDifference(progress.fractionCompleted, 1)
    }

    @Test func movesItsProgressOverATreeOfEmptyFiles() async throws {
        let folder = try TemporaryFolder.current.path
        let source = folder.appending("source")
        try FileManager.default.createDirectory(at: source.url, withIntermediateDirectories: false)
        try ["first", "second"].forEach { name in
            let file = OwnedFileDescriptor(try FileDescriptor.open(source.appending(name), .readWrite, options: .create, permissions: .ownerReadWrite))
            try file.descriptor.setExtendedAttribute("user.note", to: Data("value".utf8))
        }
        let progress = ProgressManager(totalCount: 1)
        let seen = Mutex<[Double]>([])
        try await source.copy(
            to: folder.appending("copy"), options: [.data, .extendedAttributes, .recursive],
            ignoringExtendedAttributes: { name in
                seen.withLock { fractions in fractions += name == "user.note" ? [progress.fractionCompleted] : [] }
                return false
            }, subprogress: progress.subprogress(assigningCount: 1))
        expectNoDifference(seen.withLock(\.self), [0, 0.5])
    }

    @Test func aCopyCancelledOnItsWayNamesTheEntryItLeft() async throws {
        let folder = try TemporaryFolder.current.path
        let (source, copy) = (folder.appending("source"), folder.appending("copy"))
        try FileManager.default.createDirectory(at: source.url, withIntermediateDirectories: false)
        try Data("text".utf8).write(to: source.appending("file").url)
        let file = OwnedFileDescriptor(try FileDescriptor.open(source.appending("file"), .readOnly))
        try file.descriptor.setExtendedAttribute("user.note", to: Data("value".utf8))
        let copying = Task {
            await Result { () async throws(FileError) in
                try await source.copy(to: copy, options: [.data, .extendedAttributes, .recursive]) { name in
                    unsafe withUnsafeCurrentTask { task in unsafe (name == "user.note" ? task : nil)?.cancel() }
                    return false
                }
            }
        }
        let failure = await #expect(throws: FileError.self) { try await copying.value.get() }
        expectNoDifference(failure?[case: \.copyFailed]?.cause, .canceled)
        expectNoDifference(failure?[case: \.copyFailed]?.to.lastComponent, "file")
    }

    @Test func refusesToCopyAFileOverAFolder() async throws {
        let folder = try TemporaryFolder.current.path
        let (source, occupied) = (folder.appending("source"), folder.appending("occupied"))
        try Data().write(to: source.url)
        try FileManager.default.createDirectory(at: occupied.url, withIntermediateDirectories: false)
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: occupied, options: [.data, .recursive]) }
        expectNoDifference(failure?[case: \.system]?.0, .isDirectory)
        expectNoDifference(try FileManager.default.contentsOfDirectory(atPath: occupied.string), [])
    }

    @Test(arguments: [FilePath.CopyOptions.clone, .cloneForce]) func refusesAFilterACloneCannotApply(options: FilePath.CopyOptions) async throws {
        let source = try TemporaryFolder.current.path.appending("source")
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: "copy", options: options, ignoringExtendedAttributes: { _ in true }) }
        expectNoDifference(failure?[case: \.system]?.0, .invalidArgument)
    }
}
