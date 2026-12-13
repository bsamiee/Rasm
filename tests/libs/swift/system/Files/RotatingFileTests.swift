import CustomDump
import Files
import Foundation
import TestSupport
import Testing
import TestingSupport

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.temporaryDirectory) struct RotatingFileTests {
    @Test func boundsEachFileBySizeAndDropsTheOldestBackup() throws {
        let folder = try #require(TemporaryDirectory.current)
        let file = RotatingFile(folder.appending(components: "nested", "records.log"), policy: .init(size: 8, backups: 2))
        try ["1111\n", "2222\n", "3333\n", "4444\n"].forEach { line in try file.append(Data(line.utf8), at: .testEpoch) }
        expectNoDifference(try file.urls.map { url in try String(contentsOf: url, encoding: .utf8) }, ["2222\n", "3333\n", "4444\n"])
    }

    @Test func reopensThePathAfterAnotherWriterMovesTheFile() throws {
        let folder = try #require(TemporaryDirectory.current)
        let file = RotatingFile(folder.appending(component: "records.log"))
        try file.append(Data("moved\n".utf8), at: .testEpoch)
        try FileManager.default.moveItem(at: file.url, to: folder.appending(component: "moved.log"))
        try file.append(Data("fresh\n".utf8), at: .testEpoch)
        expectNoDifference(try String(contentsOf: file.url, encoding: .utf8), "fresh\n")
    }

    @Test func removesBackupsLastWrittenBeforeTheAge() throws {
        let folder = try #require(TemporaryDirectory.current)
        let file = RotatingFile(folder.appending(component: "records.log"), policy: .init(age: .seconds(60)))
        try file.append(Data("stale\n".utf8), at: .testEpoch)
        let attributes: [FileAttributeKey: Any] = [.creationDate: Date.testEpoch, .modificationDate: Date.testEpoch]
        try FileManager.default.setAttributes(attributes, ofItemAtPath: file.url.path(percentEncoded: false))
        try file.append(Data("current\n".utf8), at: .testEpoch.addingTimeInterval(3_600))
        expectNoDifference(file.urls.filter { url in FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }, [file.url])
        expectNoDifference(try String(contentsOf: file.url, encoding: .utf8), "current\n")
    }
}
