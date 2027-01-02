internal import CasePathsCore
internal import CustomDump
internal import Darwin
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Files

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct FilePathTests {
    private let folder: FilePath
    private var source: FilePath { folder.appending("source") }
    private var copy: FilePath { folder.appending("copy") }
    private var output: FilePath { folder.appending("output") }

    init() throws { folder = try TemporaryFolder.current.path }

    // --- [COPYING]

    @Test func leavesOutTheExtendedAttributesItsFilterNames() async throws {
        try Data("text".utf8).write(to: source.url)
        let file = try FileDescriptor.open(source, .readOnly)
        try file.closeAfter { try ["user.kept", "user.left"].forEach { name in try file.setExtendedAttribute(name, to: Data("value".utf8)) } }
        try await source.copy(to: copy, options: [.data, .extendedAttributes], ignoringExtendedAttributes: { name in name == "user.left" })
        let copied = try FileDescriptor.open(copy, .readOnly)
        expectNoDifference(try copied.closeAfter { try copied.extendedAttributeNames().filter { name in name.hasPrefix("user.") } }, ["user.kept"])
        expectNoDifference(try String(contentsOf: copy.url, encoding: .utf8), "text")
    }

    @Test func aFoldersContentsAreNamedByItsExactBytesAndASeparator() {
        func bytes(of path: FilePath) -> [UInt8] { unsafe path.withContentsPlatformString { name in unsafe UnsafeBufferPointer(start: name, count: strlen(name) + 1).map(UInt8.init(bitPattern:)) } }
        let folder = FilePath(platformString: [0x2F, 0x61, CChar(bitPattern: 0xFF), 0])
        expectNoDifference([bytes(of: folder), bytes(of: "/")], [[0x2F, 0x61, 0xFF, 0x2F, 0], [0x2F, 0]])
    }

    @Test func aTreeCopiedTwiceArrivesAtItsDestinationBothTimes() async throws {
        try source.appending("inner").url.createDirectory()
        try Data("text".utf8).write(to: source.appending("inner/file").url)
        try await source.copy(to: copy, options: [.data, .recursive])
        try await source.copy(to: copy, options: [.data, .recursive])
        expectNoDifference(try FileManager.default.subpathsOfDirectory(atPath: copy.string).sorted(), ["inner", "inner/file"])
    }

    @Test func aCopyCancelledOnItsWayNamesTheEntryItLeft() async throws {
        try FileManager.default.createDirectory(at: source.url, withIntermediateDirectories: false)
        try Data("text".utf8).write(to: source.appending("file").url)
        let file = OwnedFileDescriptor(try FileDescriptor.open(source.appending("file"), .readOnly))
        try file.descriptor.setExtendedAttribute("user.note", to: Data("value".utf8))
        let actions: [String: @Sendable () -> Void] = ["user.note": Task.cancelCurrent]
        let copying = Task {
            await Result { () async throws(FileError) in
                try await source.copy(to: copy, options: [.data, .extendedAttributes, .recursive]) { name in
                    actions[name]?()
                    return false
                }
            }
        }
        let failure = await #expect(throws: FileError.self) { try await copying.value.get() }
        expectNoDifference(failure?[case: \.copyFailed]?.cause, .canceled)
        expectNoDifference(failure?[case: \.copyFailed]?.to.lastComponent, "file")
    }

    @Test func refusesToCopyAFileOverAFolder() async throws {
        let occupied = folder.appending("occupied")
        try Data().write(to: source.url)
        try FileManager.default.createDirectory(at: occupied.url, withIntermediateDirectories: false)
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: occupied, options: [.data, .recursive]) }
        expectNoDifference(failure?[case: \.system]?.0, .isDirectory)
        expectNoDifference(try FileManager.default.contentsOfDirectory(atPath: occupied.string), [])
    }

    @Test(arguments: [FilePath.CopyOptions.clone, .cloneForce]) func refusesAFilterACloneCannotApply(options: FilePath.CopyOptions) async throws {
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: copy, options: options, ignoringExtendedAttributes: { _ in true }) }
        expectNoDifference(failure?[case: \.system]?.0, .invalidArgument)
    }

    // --- [PROGRESS]

    @Test(arguments: [(FilePath.CopyOptions.data, 8), ([.data, .noFollowSource], 4), ([.data, .clone], 4), (.stat, 0)] as [(FilePath.CopyOptions, UInt64)])
    func countsWhatATreeCopiesWithoutTheFoldersInIt(options: FilePath.CopyOptions, bytes: UInt64) async throws {
        try FileManager.default.createDirectory(at: source.appending("inner").url, withIntermediateDirectories: true)
        try Data("text".utf8).write(to: source.appending("inner/file").url)
        try Data().write(to: source.appending("empty").url)
        try FileManager.default.createSymbolicLink(atPath: source.appending("link").string, withDestinationPath: "inner/file")
        let progress = ProgressManager(totalCount: 1)
        try await source.copy(to: copy, options: options.union(.recursive), subprogress: progress.subprogress(assigningCount: 1))
        expectNoDifference(progress.summary(of: \.totalByteCount), bytes)
        expectNoDifference(progress.summary(of: \.totalFileCount), 3)
        expectNoDifference(progress.fractionCompleted, 1)
    }

    @Test func movesItsProgressOverATreeOfEmptyFiles() async throws {
        try FileManager.default.createDirectory(at: source.url, withIntermediateDirectories: false)
        try ["first", "second"].forEach { name in
            let file = OwnedFileDescriptor(try FileDescriptor.open(source.appending(name), .readWrite, options: .create, permissions: .ownerReadWrite))
            try file.descriptor.setExtendedAttribute("user.note", to: Data("value".utf8))
        }
        let progress = ProgressManager(totalCount: 1)
        let seen = Recorded<(name: String, progress: Double)>()
        try await source.copy(
            to: copy, options: [.data, .extendedAttributes, .recursive],
            ignoringExtendedAttributes: { name in
                seen.append((name, progress.fractionCompleted))
                return false
            }, subprogress: progress.subprogress(assigningCount: 1))
        expectNoDifference(seen.elements.filter { $0.name == "user.note" }.map(\.progress), [0, 0.5])
    }

    @Test func progressFollowsTheLargestSampleOfAFileAndEndsOnSuccessAlone() {
        let manager = ProgressManager(totalCount: nil)
        let progress = CopyProgress(manager, bytes: 7, files: 1) { .zero }
        [4, 7, 6].forEach(progress.advance)
        progress.finishFile(6)
        expectNoDifference(manager.completedByteCount, 7)
        expectNoDifference(manager.throughput, 0)
        #expect(manager.fractionCompleted < 1)
        progress.finish()
        #expect(manager.fractionCompleted == 1)
    }

    @Test(arguments: [((1 << 53) - 1, 1 << 53), (1 << 53, (1 << 52) + 1), (UInt64(Int.max), 1 << 53)] as [(UInt64, Int)]) func progressOverAnySizeCountsInUnitsAFractionCanTellApart(
        bytes: UInt64, units: Int
    ) {
        let manager = ProgressManager(totalCount: nil)
        let progress = CopyProgress(manager, bytes: bytes, files: 1) { .zero }
        expectNoDifference(manager.totalCount, units)
        progress.finishFile(bytes)
        #expect(manager.fractionCompleted < 1)
        progress.finish()
        #expect(manager.fractionCompleted == 1)
    }

    // --- [OVERLAP]

    @Test(arguments: ["source", "source/inner", "source/absent/copy", "link/copy", "."]) func refusesToCopyATreeIntoItselfOrTheFolderHoldingIt(destination: String) async throws {
        try FileManager.default.createDirectory(at: source.appending("inner").url, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.appending("link").string, withDestinationPath: "source/inner")
        let before = try FileManager.default.subpathsOfDirectory(atPath: source.string).sorted()
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: folder.appending(destination), options: [.data, .recursive]) }
        expectNoDifference(failure?[case: \.system]?.0, .invalidArgument)
        expectNoDifference(try FileManager.default.subpathsOfDirectory(atPath: source.string).sorted(), before)
    }

    @Test(
        arguments: [("file", "file", .data), ("file", "hard", .data), ("first", "second", [.data, .noFollow]), ("file", "hard", [.data, .move, .recursive])] as [(String, String, FilePath.CopyOptions)]
    ) func refusesAnotherNameOfItsSource(source: String, destination: String, options: FilePath.CopyOptions) async throws {
        let file = folder.appending("file")
        try Data("text".utf8).write(to: file.url)
        try FileManager.default.linkItem(at: file.url, to: folder.appending("hard").url)
        try ["first", "second"].forEach { name in try FileManager.default.createSymbolicLink(atPath: folder.appending(name).string, withDestinationPath: "file") }
        let failure = await #expect(throws: FileError.self) { try await folder.appending(source).copy(to: folder.appending(destination), options: options) }
        expectNoDifference(failure?[case: \.system]?.0, .invalidArgument)
        expectNoDifference(try String(contentsOf: file.url, encoding: .utf8), "text")
    }

    @Test func aFolderOfTheOutputLinkedToTheSourceIsRefused() async throws {
        try source.appending("nested/file").url.writeAtomically(Data("text".utf8))
        try output.url.createDirectory()
        try FileManager.default.createSymbolicLink(at: output.appending("nested").url, withDestinationURL: source.url)
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: output, options: [.data, .recursive, .noFollowDestination]) }
        expectNoDifference(failure?[case: \.copyFailed]?.cause, .invalidArgument)
        expectNoDifference(try FileManager.default.subpathsOfDirectory(atPath: source.string).sorted(), ["nested", "nested/file"])
    }

    @Test(arguments: [("output/a", "source/b", true), ("output/a", "source/b", false), ("source/b", "output/a", false)]) func aFileIsNeverWrittenOverAnotherEntryOfItsTree(
        link: String, kept: String, isHard: Bool
    ) async throws {
        let (file, name) = (folder.appending(kept).url, folder.appending(link).url)
        try source.appending("a").url.writeAtomically(Data("new".utf8))
        try file.writeAtomically(Data("kept".utf8))
        try name.deletingLastPathComponent().createDirectory()
        try isHard ? FileManager.default.linkItem(at: file, to: name) : FileManager.default.createSymbolicLink(at: name, withDestinationURL: file)
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: output, options: [.data, .recursive]) }
        expectNoDifference(failure?[case: \.copyFailed]?.cause, .invalidArgument)
        expectNoDifference(failure?[case: \.copyFailed]?.to.lastComponent, "a")
        expectNoDifference(try String(contentsOf: file, encoding: .utf8), "kept")
    }

    @Test func aLinkIntoTheOutputIsCopiedAsALinkAlone() async throws {
        try source.appending("a").url.writeAtomically(Data("text".utf8))
        try FileManager.default.createSymbolicLink(at: source.appending("b").url, withDestinationURL: output.appending("a").url)
        let progress = ProgressManager(totalCount: 1)
        let counted = await #expect(throws: FileError.self) { try await source.copy(to: output, options: [.data, .recursive], subprogress: progress.subprogress(assigningCount: 1)) }
        expectNoDifference(counted?[case: \.system]?.at, source.appending("b"))
        #expect(try output.url.status() == nil)
        let followed = await #expect(throws: FileError.self) { try await source.copy(to: output, options: [.data, .recursive]) }
        expectNoDifference(followed?[case: \.copyFailed]?.from.lastComponent, "b")
        try output.url.remove()
        try await source.copy(to: output, options: [.data, .recursive, .noFollowSource])
        #expect(try output.appending("b").stat(followTargetSymlink: false).type == .symbolicLink)
    }
}
