internal import CustomDump
internal import Errors
internal import Files
internal import Foundation
internal import System
internal import Testing

@testable internal import Diagnostics

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
final class LogLineTests {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString).resolvingSymlinksInPath()

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    deinit {
        do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
    }

    @Test
    func followReadsEachLineOnceAcrossARename() async throws {
        let (current, rotated) = (folder.appending(component: "server.log"), folder.appending(component: "server.log.1"))
        try Data("before start\n".utf8).write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "server.log*")).makeAsyncIterator()
        _ = await batches.next(isolation: #isolation)
        let appended = try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec])
        _ = try appended.writeAll(Data("written before the rename\n".utf8))
        try FileManager.default.moveItem(at: current, to: rotated)
        _ = try appended.writeAll(Data("written after the rename\n".utf8))
        try appended.close()
        try Data("written to the new file\n".utf8).write(to: current)
        var read: [String] = []
        while !Set(read).isSuperset(of: ["written after the rename", "written to the new file"]), let batch = await batches.next(isolation: #isolation) {
            read += batch.lines.map(\.text)
        }
        expectNoDifference(read.sorted(), ["written after the rename", "written before the rename", "written to the new file"])
    }

    @Test
    func followReadsWhatAHeldDescriptorWrites() async throws {
        let current = folder.appending(component: "server.log")
        try Data().write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")).makeAsyncIterator()
        _ = await batches.next(isolation: #isolation)
        let held = try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec])
        var read: [String] = []
        do {
            _ = try held.writeAll(Data("first while held\n".utf8))
            _ = try held.writeAll(Data("second while held\n".utf8))
            while !read.contains("second while held"), let batch = await batches.next(isolation: #isolation) {
                read += batch.lines.map(\.text)
            }
            try held.close()
        } catch {
            do { try held.close() } catch { Issue.record(error) }
            throw error
        }
        expectNoDifference(read, ["first while held", "second while held"])
    }

    @Test
    func followReadsLinesWrittenBeforeTheFirstPull() async throws {
        let current = folder.appending(component: "server.log")
        try Data("before follow\n".utf8).write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")).makeAsyncIterator()
        let appended = try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec])
        _ = try appended.writeAll(Data("before the first pull\n".utf8))
        _ = await batches.next(isolation: #isolation)
        _ = try appended.writeAll(Data("after the first pull\n".utf8))
        try appended.close()
        var read: [String] = []
        while !read.contains("after the first pull"), let batch = await batches.next(isolation: #isolation) {
            read += batch.lines.map(\.text)
        }
        expectNoDifference(read, ["before the first pull", "after the first pull"])
    }

    @Test
    func followKeepsLinesWholeAndReadsNestedFolders() async throws {
        let (current, nested) = (folder.appending(component: "server.log"), folder.appending(components: "nested", "server.log"))
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")).makeAsyncIterator()
        _ = await batches.next(isolation: #isolation)
        try Data("in a nested folder\n".utf8).write(to: nested)
        var written = Data("separated\u{2028}within\n".utf8)
        written.append(try #require("café\nlast\n".data(using: .isoLatin1)))
        try written.write(to: current)
        var read: [LogLine] = []
        while !["last", "in a nested folder"].allSatisfy({ text in read.contains { line in line.text == text } }), let batch = await batches.next(isolation: #isolation) {
            read += batch.lines
        }
        let files: [URL: [String]] = Dictionary(grouping: read) { line in line.file.resolvingSymlinksInPath() }.mapValues { lines in lines.map(\.text) }
        expectNoDifference(files, [current: ["separated\u{2028}within", "caf\u{FFFD}", "last"], nested: ["in a nested folder"]])
    }

    @Test
    func newestReadsLinesHoldingInvalidUTF8() throws {
        try #require("café\nlast\n".data(using: .isoLatin1)).write(to: folder.appending(component: "server.log"))
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder, glob: "*.log")], since: nil, limit: 10) { _ in true }
        expectNoDifference(newest.lines.map(\.text), ["last", "caf\u{FFFD}"])
        #expect(newest.failures.isEmpty)
    }

    @Test
    func newestReassemblesMultiByteUTF8LinesSplitAcrossReadBuffers() throws {
        let padding = String(repeating: "a", count: 4094)
        let boundary = "boundary-🎉-café-résumé"
        let oversized = String(repeating: "x", count: 5000) + "-🚀"
        let content = "first\n" + padding + "\n" + boundary + "\n" + oversized + "\nlast\n"
        try Data(content.utf8).write(to: folder.appending(component: "server.log"))
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder, glob: "*.log")], since: nil, limit: 10) { _ in true }
        expectNoDifference(newest.lines.map(\.text), ["last", oversized, boundary, padding, "first"])
        #expect(newest.failures.isEmpty)
    }

    @Test(arguments: [0, 2, 4, 6, Int.max])
    func newestRanksAcrossFoldersAndKeepsEncounterOrderForEqualDates(limit: Int) throws {
        let folders = try (0..<3).map { index in
            let directory = folder.appending(component: "\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(component: "process.log")
            try Data("\(index)-older\n\(index)-newer\n".utf8).write(to: file)
            let instant = Date(timeIntervalSince1970: index == 1 ? 2000 : 1000)
            try FileManager.default.setAttributes([.modificationDate: instant], ofItemAtPath: file.path(percentEncoded: false))
            return LogLine.Folder(url: directory)
        }
        let newest = LogLine.newest(in: folders, since: nil, limit: limit) { _ in true }
        expectNoDifference(newest.lines.map(\.text), Array(["1-newer", "1-older", "0-newer", "0-older", "2-newer", "2-older"].prefix(limit)))
        #expect(newest.failures.isEmpty)
    }

    @Test
    func followHoldsIncompleteMultiByteUTF8SequenceUntilNewlineArrives() async throws {
        let current = folder.appending(component: "server.log")
        try Data().write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")).makeAsyncIterator()
        _ = await batches.next(isolation: #isolation)
        let writer = try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec])
        let firstBytes: [UInt8] = Array("prefix ".utf8) + [0xF0, 0x9F]
        let secondBytes: [UInt8] = [0x98, 0x80] + Array("\n".utf8)
        do {
            _ = try writer.writeAll(firstBytes)
            _ = try writer.writeAll(secondBytes)
            try writer.close()
        } catch {
            do { try writer.close() } catch { Issue.record(error) }
            throw error
        }
        var read: [String] = []
        while !read.contains("prefix 😀"), let batch = await batches.next(isolation: #isolation) {
            read += batch.lines.map(\.text)
        }
        expectNoDifference(read, ["prefix 😀"])
    }

    @Test
    func closingPropagatesCloseErrorsAndCombinesOperationAndCloseErrors() throws {
        let file = folder.appending(component: "closing.log")
        try Data("line\n".utf8).write(to: file)

        let closeOnly = try FileDescriptor.open(file.filePath, .readOnly, options: .closeOnExec)
        let closeFailure = #expect(throws: Errno.self) {
            try closeOnly.closing {
                try closeOnly.close()
                return 42
            }
        }
        expectNoDifference(closeFailure, .badFileDescriptor)

        let both = try FileDescriptor.open(file.filePath, .readOnly, options: .closeOnExec)
        let combined = #expect(throws: AggregateError<any Error>.self) {
            try both.closing { () throws -> Void in
                try both.close()
                throw Errno.ioError
            }
        }
        expectNoDifference(combined?.first as? Errno, .ioError)
        expectNoDifference(combined?.remaining.compactMap { error in error as? Errno }, [.badFileDescriptor])
    }
}
