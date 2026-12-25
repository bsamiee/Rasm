internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

private func lines(of reads: some AsyncSequence<Result<LogLine, FileError>, Never> & Sendable, until awaited: Set<String>) async throws -> [LogLine] {
    var (awaited, read) = (awaited, [LogLine]())
    _ = try await reads.first { line in
        read.append(try line.get())
        awaited.remove(read.last?.text ?? "")
        return awaited.isEmpty
    }
    return read
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct LogLineTests {
    let folder: URL
    let current: URL

    init() throws {
        folder = try TemporaryFolder.current.url.canonical()
        current = folder.appending(component: "server.log")
    }

    // --- [FOLLOWING]

    private func append(_ writes: [Data], beforeClosing work: () async throws -> Void = {}) async throws {
        let writer = OwnedFileDescriptor(try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec]))
        try writes.forEach { bytes in _ = try writer.descriptor.writeAll(bytes) }
        try await work()
    }

    @Test func followReadsWhatWasWrittenSinceTheCallOnceAcrossARename() async throws {
        try Data("before the call\n".utf8).write(to: current)
        let reads = LogLine.follow(in: LogLine.Folder(url: folder, glob: "server.log*"))
        try await append([Data("before the rename\n".utf8)]) {
            let renamed = OwnedFileDescriptor(try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec]))
            try FileManager.default.moveItem(at: current, to: folder.appending(component: "server.log.1"))
            _ = try renamed.descriptor.writeAll(Data("after the rename\n".utf8))
        }
        try Data("to the new file\n".utf8).write(to: current)
        let read = try await lines(of: reads, until: ["after the rename", "to the new file"])
        expectNoDifference(read.map(\.text).sorted(), ["after the rename", "before the rename", "to the new file"])
    }

    @Test func followReadsWhatAnOpenDescriptorWrites() async throws {
        try Data().write(to: current)
        let reads = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log"))
        try await append([Data("first\n".utf8), Data("second\n".utf8)]) {
            let read = try await lines(of: reads, until: ["second"])
            expectNoDifference(read.map(\.text), ["first", "second"])
        }
    }

    @Test func followHoldsALineUntilItsNewlineArrives() async throws {
        try Data().write(to: current)
        let reads = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log"))
        try await append([Data(Array("prefix ".utf8) + [0xF0, 0x9F]), Data([0x98, 0x80] + Array("\n".utf8))])
        let read = try await lines(of: reads, until: ["prefix 😀"])
        expectNoDifference(read.map(\.text), ["prefix 😀"])
    }

    @Test func followReadsNestedFoldersAndEndsALineAtANewlineAlone() async throws {
        let nested = folder.appending(components: "nested", "server.log")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: current)
        let reads = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log"))
        try Data("nested\n".utf8).write(to: nested)
        try (Data("separated\u{2028}within\n".utf8) + #require("café\nlast\n".data(using: .isoLatin1))).write(to: current)
        let read = try await lines(of: reads, until: ["last", "nested"])
        let files: [URL: [String]] = Dictionary(grouping: read, by: \.file).mapValues { lines in lines.map(\.text) }
        expectNoDifference(files, [current: ["separated\u{2028}within", "caf\u{FFFD}", "last"], nested: ["nested"]])
    }

    @Test func followReadsEachLineOnceWhenMoreFilesChangeThanItKeepsOpen() async throws {
        let reads = LogLine.follow(in: LogLine.Folder(url: folder), openFiles: 2)
        let texts = (0..<7).map { index in "line of \(index)" }
        try texts.enumerated().forEach { index, text in try Data("\(text)\n".utf8).write(to: folder.appending(component: "\(index).log")) }
        let read = try await lines(of: reads, until: Set(texts))
        expectNoDifference(read.map(\.text).sorted(), texts)
    }

    @Test func followReadsTheLastLinesOfADeletedFile() async throws {
        var reads = LogLine.follow(in: LogLine.Folder(url: folder)).makeAsyncIterator()
        try Data("first\n".utf8).write(to: current)
        let first = try await reads.next()?.get().text
        try await append([Data("last\n".utf8)]) { try FileManager.default.removeItem(at: current) }
        let last = try await reads.next()?.get().text
        expectNoDifference([first, last], ["first", "last"])
    }

    @Test func aLineWithoutAnEndIsReadInPiecesOfTheStatedSize() async throws {
        let (size, endless) = (100 << 10, Data(repeating: UInt8(ascii: "x"), count: 1 << 20))
        let reads = LogLine.follow(in: LogLine.Folder(url: folder), maxLineBytes: size)
        try (endless + Data("\nend\n".utf8)).write(to: current)
        let followed = try await lines(of: reads, until: ["end"])
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder)], limit: .max, maxLineBytes: size).lines
        [followed, newest].forEach { read in
            expectNoDifference(read.reduce(0) { total, line in total + line.text.utf8.count }, endless.count + 3)
            #expect(read.allSatisfy { line in line.text.utf8.count < size * 2 })
        }
    }

    // --- [NEWEST]

    @Test func newestReadsLinesLongerThanAReadAndSplitBetweenTwo() throws {
        let padding = String(repeating: "a", count: (64 << 10) - 30)
        let content = ["first", "", String(repeating: "x", count: 200 << 10) + "🚀", "boundary-🎉-café-résumé", padding, "last"]
        try Data((content.joined(separator: "\n") + "\n").utf8).write(to: current)
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder, glob: "*.log")], limit: 10)
        expectNoDifference(newest.lines.map(\.text), content.filter { line in !line.isEmpty }.reversed())
        #expect(newest.failures.isEmpty)
    }

    @Test func newestReplacesBytesThatAreNoUTF8() throws {
        try #require("café\nlast\n".data(using: .isoLatin1)).write(to: current)
        expectNoDifference(LogLine.newest(in: [LogLine.Folder(url: folder)], limit: 10).lines.map(\.text), ["last", "caf\u{FFFD}"])
    }

    @Test func newestEndsAtTheFirstLineBeforeTheDateAsked() throws {
        let stamped = ["2025-01-01T00:00:01.250Z", "2025-01-01T00:00:02Z", "2025-01-01T00:00:03Z"].map { date in #"{"timestamp":"\#(date)"}"# }
        try Data((stamped.joined(separator: "\n") + "\nunstamped\n").utf8).write(to: current)
        let since = try Date("2025-01-01T00:00:02Z", strategy: .iso8601)
        expectNoDifference(LogLine.newest(in: [LogLine.Folder(url: folder)], since: since, limit: 10).lines.map(\.text), ["unstamped", stamped[2], stamped[1]])
    }

    private func write(_ text: String, to name: String, modified: TimeInterval) throws -> URL {
        let file = folder.appending(components: name, "process.log")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: file.path(percentEncoded: false))
        return file
    }

    @Test(arguments: [0, 2, 4, 6, Int.max]) func newestRanksAcrossFoldersAndKeepsTheirOrderForEqualDates(limit: Int) throws {
        let folders = try [("0", 1000.0), ("1", 2000), ("2", 1000)].map { name, modified in
            LogLine.Folder(url: try write("\(name)-older\n\(name)-newer\n", to: name, modified: modified).deletingLastPathComponent())
        }
        let newest = LogLine.newest(in: folders, limit: limit)
        expectNoDifference(newest.lines.map(\.text), Array(["1-newer", "1-older", "0-newer", "0-older", "2-newer", "2-older"].prefix(limit)))
        #expect(newest.failures.isEmpty)
    }

    @Test(arguments: [(limit: 1, refused: 0), (limit: 2, refused: 1)]) func newestOpensAFileOnlyWhileItsLinesCanRank(limit: Int, refused: Int) throws {
        _ = try write("new\n", to: "new", modified: 2000)
        let old = try write("old\n", to: "old", modified: 1000)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: old.path(percentEncoded: false))
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder)], limit: limit)
        expectNoDifference(newest.lines.map(\.text), ["new"])
        expectNoDifference(newest.failures.count, refused)
    }

    @Test func newestReadsTheRestBesideAFolderItCannotOpen() throws {
        _ = try write("readable\n", to: "readable", modified: 1000)
        let closed = folder.appending(component: "closed", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { #expect(throws: Never.self) { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path(percentEncoded: false)) } }
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder), LogLine.Folder(url: folder.appending(component: "absent"))], limit: 10)
        expectNoDifference(newest.lines.map(\.text), ["readable"])
        expectNoDifference(newest.failures.count, 1)
    }
}
