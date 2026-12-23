internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [OPERATIONS] ----------------------------------------------------------------------

private func collectLines(
    from batches: inout some AsyncIteratorProtocol<(lines: [LogLine], failures: [HostingError]), Never>, until required: Set<String>, collected: consuming [LogLine] = [],
    isolation: isolated (any Actor)? = #isolation
) async -> [LogLine] {
    switch await batches.next(isolation: isolation) {
    case nil: return collected
    case let batch?:
        var lines = consume collected
        lines.append(contentsOf: batch.lines)
        let missing = required.subtracting(batch.lines.lazy.map(\.text))
        switch missing.first {
        case nil: return lines
        case .some: return await collectLines(from: &batches, until: missing, collected: consume lines, isolation: isolation)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryDirectory, .timeLimit(.minutes(1))) struct LogLineTests {
    let folder: URL

    init() throws { folder = try #require(TemporaryDirectory.current) }

    @Test func followReadsEachLineOnceAcrossARename() async throws {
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
        let read = await collectLines(from: &batches, until: ["written after the rename", "written to the new file"])
        expectNoDifference(read.map(\.text).sorted(), ["written after the rename", "written before the rename", "written to the new file"])
    }

    @Test func followReadsWhatAHeldDescriptorWrites() async throws {
        let current = folder.appending(component: "server.log")
        try Data().write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")).makeAsyncIterator()
        _ = await batches.next(isolation: #isolation)
        let held = try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec])
        let read = try await AggregateError<any Error>.withCleanup(
            {
                _ = try held.writeAll(Data("first while held\n".utf8))
                _ = try held.writeAll(Data("second while held\n".utf8))
                return await collectLines(from: &batches, until: ["second while held"])
            }, cleanup: { try held.close() })
        expectNoDifference(read.map(\.text), ["first while held", "second while held"])
    }

    @Test func followReadsLinesWrittenBeforeTheFirstPull() async throws {
        let current = folder.appending(component: "server.log")
        try Data("before follow\n".utf8).write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")).makeAsyncIterator()
        let appended = try FileDescriptor.open(current.filePath, .writeOnly, options: [.append, .closeOnExec])
        _ = try appended.writeAll(Data("before the first pull\n".utf8))
        _ = await batches.next(isolation: #isolation)
        _ = try appended.writeAll(Data("after the first pull\n".utf8))
        try appended.close()
        let read = await collectLines(from: &batches, until: ["after the first pull"])
        expectNoDifference(read.map(\.text), ["before the first pull", "after the first pull"])
    }

    @Test func followKeepsLinesWholeAndReadsNestedFolders() async throws {
        let (current, nested) = (folder.appending(component: "server.log"), folder.appending(components: "nested", "server.log"))
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: current)
        var batches = LogLine.follow(in: LogLine.Folder(url: folder, glob: "*.log")).makeAsyncIterator()
        _ = await batches.next(isolation: #isolation)
        try Data("in a nested folder\n".utf8).write(to: nested)
        var written = Data("separated\u{2028}within\n".utf8)
        written.append(try #require("café\nlast\n".data(using: .isoLatin1)))
        try written.write(to: current)
        let read = await collectLines(from: &batches, until: ["last", "in a nested folder"])
        let files: [URL: [String]] = Dictionary(grouping: read) { line in line.file.resolvingSymlinksInPath() }.mapValues { lines in lines.map(\.text) }
        expectNoDifference(files, [current: ["separated\u{2028}within", "caf\u{FFFD}", "last"], nested: ["in a nested folder"]])
    }

    @Test func followHoldsIncompleteMultiByteUTF8SequenceUntilNewlineArrives() async throws {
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
        let read = await collectLines(from: &batches, until: ["prefix 😀"])
        expectNoDifference(read.map(\.text), ["prefix 😀"])
    }

    @Test func newestReadsLinesHoldingInvalidUTF8() throws {
        try #require("café\nlast\n".data(using: .isoLatin1)).write(to: folder.appending(component: "server.log"))
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder, glob: "*.log")], since: nil, limit: 10) { _ in true }
        expectNoDifference(newest.lines.map(\.text), ["last", "caf\u{FFFD}"])
        #expect(newest.failures.isEmpty)
    }

    @Test func newestReassemblesMultiByteUTF8LinesSplitAcrossReadBuffers() throws {
        let padding = String(repeating: "a", count: 4094)
        let boundary = "boundary-🎉-café-résumé"
        let oversized = String(repeating: "x", count: 5000) + "-🚀"
        let content = "first\n" + padding + "\n" + boundary + "\n" + oversized + "\nlast\n"
        try Data(content.utf8).write(to: folder.appending(component: "server.log"))
        let newest = LogLine.newest(in: [LogLine.Folder(url: folder, glob: "*.log")], since: nil, limit: 10) { _ in true }
        expectNoDifference(newest.lines.map(\.text), ["last", oversized, boundary, padding, "first"])
        #expect(newest.failures.isEmpty)
    }

    @Test(arguments: [0, 2, 4, 6, Int.max]) func newestRanksAcrossFoldersAndKeepsEncounterOrderForEqualDates(limit: Int) throws {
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

    @Test func closingPropagatesCloseErrorsAndCombinesOperationAndCloseErrors() {
        let invalid = FileDescriptor(rawValue: -1)
        let mapClose = { (code: Errno) in FileError(.system(code, at: nil)) }
        let closeFailure = #expect(throws: FileError.self) { try invalid.closing(after: { () throws(FileError) in 42 }, mapClose: mapClose, combine: FileError.combined) }
        expectNoDifference(closeFailure?.reason[case: \.system]?.0, .badFileDescriptor)

        let combined = #expect(throws: FileError.self) {
            try invalid.closing(after: { () throws(FileError) in throw FileError(.system(.ioError, at: nil)) }, mapClose: mapClose, combine: FileError.combined)
        }
        expectNoDifference(combined?.reason[case: \.aggregate]?.errors.compactMap { error in error.reason[case: \.system]?.0 }, [.ioError, .badFileDescriptor])
    }
}
