import CustomDump
import Files
import Foundation
import TestSupport
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct RotatingFileTests {
    @Test
    func boundsEachFileBySizeAndDropsTheOldestBackup() async throws {
        try await withTemporaryDirectory { folder in
            let file = RotatingFile(folder.appending(components: "nested", "records.log"), size: 8, backups: 2)
            for line in ["1111\n", "2222\n", "3333\n", "4444\n"] { try file.append(Data(line.utf8), at: .testEpoch) }
            expectNoDifference(try file.urls.map { url in try String(contentsOf: url, encoding: .utf8) }, ["2222\n", "3333\n", "4444\n"])
        }
    }

    @Test
    func reopensThePathAfterAnotherWriterMovesTheFile() async throws {
        try await withTemporaryDirectory { folder in
            let file = RotatingFile(folder.appending(component: "records.log"))
            try file.append(Data("moved\n".utf8), at: .testEpoch)
            try FileManager.default.moveItem(at: file.url, to: folder.appending(component: "moved.log"))
            try file.append(Data("fresh\n".utf8), at: .testEpoch)
            expectNoDifference(try String(contentsOf: file.url, encoding: .utf8), "fresh\n")
        }
    }

    @Test
    func removesBackupsLastWrittenBeforeTheAge() async throws {
        try await withTemporaryDirectory { folder in
            let file = RotatingFile(folder.appending(component: "records.log"), age: .seconds(60))
            try file.append(Data("stale\n".utf8), at: .testEpoch)
            let attributes: [FileAttributeKey: Any] = [.creationDate: Date.testEpoch, .modificationDate: Date.testEpoch]
            try FileManager.default.setAttributes(attributes, ofItemAtPath: file.url.path(percentEncoded: false))
            try file.append(Data("current\n".utf8), at: .testEpoch.addingTimeInterval(3_600))
            expectNoDifference(file.urls.filter { url in FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }, [file.url])
            expectNoDifference(try String(contentsOf: file.url, encoding: .utf8), "current\n")
        }
    }
}
