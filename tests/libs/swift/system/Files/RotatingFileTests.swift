internal import CustomDump
internal import Files
internal import Fixtures
internal import Foundation
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct RotatingFileTests {
    @Test(arguments: [(7, ["1111\n22"]), (8, ["1111\n222"]), (9, ["1111\n", "2222"])]) func movesAFullFileAsideBeforeTheRecordPassingItsSize(size: Int, contents: [String]) throws {
        let file = RotatingFile(try TemporaryFolder.current.url.appending(component: "records.log"), policy: .init(size: 8, backups: 1))
        try ["1111\n", String(repeating: "2", count: size - 5)].forEach { record in try file.append(Data(record.utf8)) }
        expectNoDifference(try file.urls.compactMap { url in try url.ifPresent { try String(contentsOf: url, encoding: .utf8) } }, contents)
    }

    @Test func dropsTheOldestBackup() throws {
        let file = RotatingFile(try TemporaryFolder.current.url.appending(components: "nested", "records.log"), policy: .init(size: 8, backups: 2))
        try ["1111\n", "2222\n", "3333\n", "4444\n"].forEach { line in try file.append(Data(line.utf8)) }
        expectNoDifference(try file.urls.map { url in try String(contentsOf: url, encoding: .utf8) }, ["2222\n", "3333\n", "4444\n"])
    }

    @Test func reopensThePathAfterAnotherWriterMovesTheFile() throws {
        let folder = try TemporaryFolder.current.url
        let file = RotatingFile(folder.appending(component: "records.log"))
        try file.append(Data("moved\n".utf8))
        try FileManager.default.moveItem(at: file.url, to: folder.appending(component: "moved.log"))
        try file.append(Data("fresh\n".utf8))
        expectNoDifference(try String(contentsOf: file.url, encoding: .utf8), "fresh\n")
    }

    @Test(arguments: [(59.0, "stale\ncurrent\n"), (60, "current\n")]) func removesAFileLastWrittenAtTheAge(age: TimeInterval, contents: String) throws {
        let file = RotatingFile(try TemporaryFolder.current.url.appending(component: "records.log"), policy: .init(age: .seconds(60)))
        try file.append(Data("stale\n".utf8), at: .testEpoch)
        try FileManager.default.setAttributes([.creationDate: Date.testEpoch, .modificationDate: Date.testEpoch], ofItemAtPath: file.url.path(percentEncoded: false))
        try file.append(Data("current\n".utf8), at: .testEpoch.addingTimeInterval(age))
        expectNoDifference(file.urls.filter { url in FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }, [file.url])
        expectNoDifference(try String(contentsOf: file.url, encoding: .utf8), contents)
    }
}
