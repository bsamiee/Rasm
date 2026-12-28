internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct PipelineArchivesTests {
    @Test func loadsEachFileWrittenSinceTheLibraryWasBuiltAndRemovesTheRest() throws {
        let folder = try TemporaryFolder.current.url
        let built = Date(timeIntervalSinceReferenceDate: 1_000)
        try [("a", built), ("b", built + 60), ("c", built - 60), ("unreadable", built + 60)].forEach { name, date in
            let file = folder.appending(component: name)
            try Data(name.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))
        }
        let loaded = PipelineArchives(folder: folder, built: built).load { file in file.lastPathComponent == "unreadable" ? nil : file.lastPathComponent }
        expectNoDifference(loaded, ["a", "b"])
        expectNoDifference(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted(), ["a", "b"])
    }
}
