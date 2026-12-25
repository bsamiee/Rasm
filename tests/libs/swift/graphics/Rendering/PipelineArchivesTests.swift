internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct PipelineArchivesTests {
    private let built = Date(timeIntervalSinceReferenceDate: 1_000)

    private func write(_ name: String, at date: Date, in folder: URL) throws {
        let file = folder.appending(component: name)
        try Data(name.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))
    }

    private func names(in folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted() }

    @Test func loadsEachFileWrittenSinceTheLibraryWasBuiltAndRemovesTheRest() throws {
        let folder = try TemporaryFolder.current.url
        try write("a", at: built, in: folder)
        try write("b", at: built + 60, in: folder)
        try write("c", at: built - 60, in: folder)
        try write("d", at: built + 60, in: folder)
        let loaded = PipelineArchives(folder: folder, built: built).load { file in file.lastPathComponent == "d" ? nil : file.lastPathComponent }
        expectNoDifference(loaded, ["a", "b"])
        expectNoDifference(try names(in: folder), ["a", "b"])
    }

    @Test func givesEachFlushAFileOfItsOwnInAFolderItMakes() throws {
        let folder = try TemporaryFolder.current.url.appending(component: "archives")
        let archives = PipelineArchives(folder: folder, built: built)
        #expect(archives.load { $0 }.isEmpty)
        let (first, second) = (try archives.next(), try archives.next())
        #expect(first != second)
        try Data().write(to: first)
        try Data().write(to: second)
        expectNoDifference(archives.load { $0 }.count, 2)
    }
}
