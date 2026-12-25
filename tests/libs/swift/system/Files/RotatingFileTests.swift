internal import CustomDump
internal import Files
internal import Fixtures
internal import Foundation
internal import System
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

    @Test(arguments: [(UInt(1), ["first\nlate\n", "fresh\n"]), (0, ["first\n", "late\nfresh\n"])]) func followsThePathWithinItsRefreshAndAtOnceWhereARotationDeletes(
        backups: UInt, contents: [String]
    ) throws {
        let folder = try TemporaryFolder.current.url
        let (moved, file) = (folder.appending(component: "moved.log"), RotatingFile(folder.appending(component: "records.log"), policy: .init(backups: backups, refresh: .seconds(5))))
        try file.append(Data("first\n".utf8), at: .testEpoch)
        try FileManager.default.moveItem(at: file.url, to: moved)
        try file.append(Data("late\n".utf8), at: .testEpoch.addingTimeInterval(4))
        try file.append(Data("fresh\n".utf8), at: .testEpoch.addingTimeInterval(5))
        expectNoDifference(try [moved, file.url].map { url in try String(contentsOf: url, encoding: .utf8) }, contents)
    }

    @Test(arguments: [[], ["opened\n"]]) func aFileAnotherProcessHoldsTakesTheRecordAndLosesNoBackup(earlier: [String]) throws {
        let folder = try TemporaryFolder.current.url
        let file = RotatingFile(folder.appending(component: "records.log"), policy: .init(size: 8, age: .seconds(60), backups: 1, refresh: .zero))
        try earlier.forEach { record in
            try file.append(Data(record.utf8), at: .testEpoch)
            try FileManager.default.moveItem(at: file.url, to: folder.appending(component: "moved.log"))
        }
        try Data("current\n".utf8).write(to: file.url)
        try Data("backup\n".utf8).write(to: file.urls[0])
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-61)], ofItemAtPath: file.urls[0].path(percentEncoded: false))
        let other = OwnedFileDescriptor(try FileDescriptor.open(file.url.filePath, .readOnly))
        #expect(try other.descriptor.tryLock(.exclusive))
        try file.append(Data("held\n".utf8), at: .testEpoch)
        let contents = { try file.urls.map { url in try url.contents().map { data in String(decoding: data, as: UTF8.self) } } }
        expectNoDifference(try contents(), ["backup\n", "current\nheld\n"])
        try other.descriptor.unlock()
        try file.append(Data("free\n".utf8), at: .testEpoch)
        expectNoDifference(try contents(), ["current\nheld\n", "free\n"])
    }

    @Test func keepsEachRecordOfTwoWritersOverOneFile() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "records.log")
        let policy = RotatingFile.Policy(size: 64, backups: 400, refresh: .milliseconds(1))
        let writers = [RotatingFile(url, policy: policy), RotatingFile(url, policy: policy)]
        let records = writers.enumerated().map { writer in (0..<500).map { line in "\(writer.offset) \(line)" } }
        try await withThrowingTaskGroup { group in
            zip(writers, records).forEach { writer, records in group.addTask { try records.forEach { record in try writer.append(Data((record + "\n").utf8)) } } }
            try await group.waitForAll()
        }
        let written = try writers[0].urls.compactMap { url in try url.contents() }.flatMap { data in String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init) }
        expectNoDifference(written.sorted(), records.flatMap(\.self).sorted())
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
