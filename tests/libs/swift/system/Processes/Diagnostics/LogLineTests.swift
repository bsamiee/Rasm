internal import CasePathsCore
internal import CustomDump
internal import Darwin
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Departure: CaseIterable { case returned, thrown, cancelled }

private func lines(of reads: some AsyncSequence<Result<LogLine, FileError>, Never> & Sendable, until awaited: Set<String>) async throws -> [LogLine] {
    var (awaited, read) = (awaited, [LogLine]())
    _ = try await reads.first { line in
        let line = try line.get()
        read.append(line)
        awaited.remove(line.text)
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

    private func append(_ writes: [Data], beforeClosing work: () async throws -> Void = {}) async throws {
        let writer = OwnedFileDescriptor(try FileDescriptor.open(current.localPath, .writeOnly, options: [.append, .closeOnExec]))
        try writes.forEach { bytes in _ = try writer.descriptor.writeAll(bytes) }
        try await work()
    }

    private func write(_ text: String, to name: String, modified: TimeInterval) throws -> URL {
        let file = folder.appending(components: name, "process.log")
        try file.deletingLastPathComponent().createDirectory()
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: file.path(percentEncoded: false))
        return file
    }

    // --- [FOLLOWING]

    @Test func followReadsWhatAnOpenDescriptorWrites() async throws {
        try Data().write(to: current)
        try await LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")) { reads in
            try await append([Data("first\n".utf8), Data("second\n".utf8)]) {
                let read = try await lines(of: reads, until: ["second"])
                expectNoDifference(read.map(\.text), ["first", "second"])
            }
        }
    }

    @Test func followHoldsALineUntilItsNewlineArrives() async throws {
        try Data().write(to: current)
        try await LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")) { updates in
            var reads = updates.makeAsyncIterator()
            try await append([Data(Array("ready\nprefix ".utf8) + [0xF0, 0x9F])])
            let ready = try await reads.next(isolation: #isolation)?.get().text
            expectNoDifference(ready, "ready")
            try await append([Data([0x98, 0x80] + Array("\n".utf8))])
            let joined = try await reads.next(isolation: #isolation)?.get().text
            expectNoDifference(joined, "prefix 😀")
        }
    }

    @Test func followReadsNestedFoldersAndEndsALineAtANewlineAlone() async throws {
        let nested = folder.appending(components: "nested", "server.log")
        try nested.deletingLastPathComponent().createDirectory()
        try Data().write(to: current)
        try await LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")) { reads in
            try Data("nested\n".utf8).write(to: nested)
            try (Data("separated\u{2028}within\n".utf8) + #require("café\nlast\n".data(using: .isoLatin1))).write(to: current)
            let read = try await lines(of: reads, until: ["last", "nested"])
            let files: [URL: [String]] = Dictionary(grouping: read, by: \.file).mapValues { lines in lines.map(\.text) }
            expectNoDifference(files, [current: ["separated\u{2028}within", "caf\u{FFFD}", "last"], nested: ["nested"]])
        }
    }

    @Test(arguments: [5, 100 << 10]) func aLineWithoutAnEndIsReadInPiecesOfTheStatedSize(size: Int) async throws {
        let source = LogLine.Folder(url: folder)
        try await LogLine.follow(in: source, maxLineBytes: size) { reads in
            let below = String(repeating: "a", count: size - 1)
            let exact = String(repeating: "b", count: size)
            let above = "c" + below + "d"
            try Data("\(below)\n\(exact)\n\(above)\nend\n".utf8).write(to: current)
            let followed = try await lines(of: reads, until: ["end"])
            let newest = LogLine.newest(in: [source], limit: .max, maxLineBytes: size)
            expectNoDifference(followed.map(\.text), [below, exact, "c" + below, "d", "end"])
            expectNoDifference(newest.lines.map(\.text), ["end", below + "d", "c", exact, below])
            #expect(newest.failures.isEmpty)
        }
    }

    @Test func followReadsWhatWasWrittenSinceTheCallOnceAcrossARename() async throws {
        try Data("before the call\n".utf8).write(to: current)
        try await LogLine.follow(in: LogLine.Folder(url: folder, glob: "server.log*")) { reads in
            try await append([Data("before the rename\n".utf8)]) {
                let renamed = OwnedFileDescriptor(try FileDescriptor.open(current.localPath, .writeOnly, options: [.append, .closeOnExec]))
                try FileManager.default.moveItem(at: current, to: folder.appending(component: "server.log.1"))
                _ = try renamed.descriptor.writeAll(Data("after the rename\n".utf8))
            }
            try Data("to the new file\n".utf8).write(to: current)
            let read = try await lines(of: reads, until: ["after the rename", "to the new file"])
            expectNoDifference(read.map(\.text).sorted(), ["after the rename", "before the rename", "to the new file"])
        }
    }

    @Test func followReadsAFileOnceUnderEachOfItsNames() async throws {
        try await LogLine.follow(in: LogLine.Folder(url: folder)) { reads in
            try Data("first\n".utf8).write(to: current)
            let first = try await lines(of: reads, until: ["first"])
            try await append([Data("next\n".utf8)]) {
                let renamed = folder.appending(component: "renamed.log")
                try FileManager.default.moveItem(at: current, to: renamed)
                try FileManager.default.linkItem(at: renamed, to: folder.appending(component: "alias.log"))
            }
            let next = try await lines(of: reads, until: ["next"])
            try Data("end\n".utf8).write(to: folder.appending(component: "end.log"))
            let end = try await lines(of: reads, until: ["end"])
            expectNoDifference((first + next + end).map(\.text), ["first", "next", "end"])
        }
    }

    @Test func followReadsTheLinesOfAFolderMovedIn() async throws {
        let (root, staged) = (folder.appending(component: "logs"), folder.appending(component: "staged"))
        try root.createDirectory()
        try staged.appending(component: "moved.log").writeAtomically(Data("moved\n".utf8))
        try await LogLine.follow(in: LogLine.Folder(url: root, glob: "*.log")) { reads in
            try FileManager.default.moveItem(at: staged, to: root.appending(component: "nested"))
            let read = try await lines(of: reads, until: ["moved"])
            expectNoDifference(read.map(\.file), [root.appending(components: "nested", "moved.log")])
        }
    }

    @Test func aShrinkRemovesThePrefixBeforeMoreBytesArrive() async throws {
        try Data().write(to: current)
        try await LogLine.follow(in: .init(url: folder)) { updates in
            var iterator = updates.makeAsyncIterator()
            try await append([Data("first\nstale ".utf8)])
            #expect(try await iterator.next(isolation: #isolation)?.get().text == "first")
            let writer = try FileHandle(forWritingTo: current)
            try writer.truncate(atOffset: 0)
            try writer.write(contentsOf: Data("x\n".utf8))
            #expect(try await iterator.next(isolation: #isolation)?.get().text == "x")
            try writer.write(contentsOf: Data("next\n".utf8))
            try writer.close()
            #expect(try await iterator.next(isolation: #isolation)?.get().text == "next")
        }
    }

    @Test func followReadsTheLastLinesOfADeletedFile() async throws {
        try await LogLine.follow(in: LogLine.Folder(url: folder)) { updates in
            var reads = updates.makeAsyncIterator()
            try Data("first\n".utf8).write(to: current)
            let first = try await reads.next(isolation: #isolation)?.get().text
            try await append([Data("last\n".utf8)]) { try FileManager.default.removeItem(at: current) }
            let last = try await reads.next(isolation: #isolation)?.get().text
            expectNoDifference([first, last], ["first", "last"])
        }
    }

    @Test func followReadsEachLineOnceWhenMoreFilesChangeThanItKeepsOpen() async throws {
        try await LogLine.follow(in: LogLine.Folder(url: folder), openFiles: 1) { updates in
            var reads = updates.makeAsyncIterator()
            try Data("first\nheld ".utf8).write(to: current)
            let first = try await reads.next(isolation: #isolation)?.get().text
            try Data("other\n".utf8).write(to: folder.appending(component: "other.log"))
            let other = try await reads.next(isolation: #isolation)?.get().text
            try await append([Data("over\nlast\n".utf8)])
            let resumed = try await reads.next(isolation: #isolation)?.get().text
            let last = try await reads.next(isolation: #isolation)?.get().text
            expectNoDifference([first, other, resumed, last], ["first", "other", "held over", "last"])
        }
    }

    @Test func followKeepsItsPlaceInAFileWhoseFolderClosedForAWhile() async throws {
        let nested = folder.appending(component: "nested")
        let file = nested.appending(component: "server.log")
        let allow = { (permissions: Int) in try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: nested.path(percentEncoded: false)) }
        defer { #expect(throws: Never.self) { try allow(0o700) } }
        try await LogLine.follow(in: LogLine.Folder(url: folder), openFiles: 1) { updates in
            var reads = updates.makeAsyncIterator()
            try nested.createDirectory()
            try Data("first\nheld ".utf8).write(to: file)
            let first = try await reads.next(isolation: #isolation)?.get().text
            try Data("other\n".utf8).write(to: folder.appending(component: "other.log"))
            let other = try await reads.next(isolation: #isolation)?.get().text
            try allow(0)
            let refused = await reads.next(isolation: #isolation)
            let failure = try #require(refused?[case: \.failure])
            #expect(failure[case: \.system]?.0 == .permissionDenied || failure[case: \.cocoa]?.code == .fileReadNoPermission, "\(failure)")
            try allow(0o700)
            let writer = try FileHandle(forWritingTo: file)
            try writer.seekToEnd()
            try writer.write(contentsOf: Data("over\nlast\n".utf8))
            try writer.close()
            let resumed = try await lines(of: updates, until: ["last"])
            expectNoDifference([first, other], ["first", "other"])
            expectNoDifference(resumed.map(\.text), ["held over", "last"])
        }
    }

    @Test func followReportsAFolderItCannotWatchAndEnds() async throws {
        let remote = LogLine.Folder(url: try #require(URL(string: "https://example.com/logs")))
        let results = await LogLine.follow(in: remote) { reads in await reads.reduce(into: [URL?]()) { results, line in results.append(line[case: \.failure]?[case: \.invalidPath]) } }
        expectNoDifference(results, [remote.url])
    }

    @Test(arguments: Departure.allCases) fileprivate func leavingWhileALineWaitsClosesItsFile(departure: Departure) async throws {
        let (own, path) = (try ProcessInstance.current(), try current.localPath)
        let isOpen = { @Sendable in try ProcessInstance.all(in: .opening(path)).contains(own) }
        let left = await Task { [folder, current] in
            await Result {
                try await LogLine.follow(in: LogLine.Folder(url: folder)) { updates in
                    try Data("first\npending\n".utf8).write(to: current)
                    let first = try await updates.first { _ in true }?.get()
                    #expect(first?.text == "first")
                    #expect(try isOpen())
                    switch departure {
                    case .returned: ()
                    case .thrown: throw Errno.ioError
                    case .cancelled: Task.cancelCurrent()
                    }
                    return true
                }
            }
        }.value
        expectNoDifference(left[case: \.failure] as? Errno, departure == .thrown ? .ioError : nil)
        expectNoDifference(left[case: \.success], departure == .thrown ? nil : true)
        #expect(try !isOpen())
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
