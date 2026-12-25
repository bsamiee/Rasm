import CoreServices.FSEvents
import CustomDump
import Fixtures
import Foundation
import System
import TestSupport
import Testing

@testable import Files

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct FileEventTests {
    @Test func readsAnEventOfEachPathAndNoneWithoutOne() {
        let fields: [NSDictionary?] = [
            [kFSEventStreamEventExtendedDataPathKey: "/tmp/alpha.log", kFSEventStreamEventExtendedFileIDKey: UInt64(42), kFSEventStreamEventExtendedDocIDKey: 7],
            [kFSEventStreamEventExtendedFileIDKey: UInt64(99)], [kFSEventStreamEventExtendedDataPathKey: "/tmp/folder"], nil
        ]
        let events = zip(fields, [FileEvent.Flags.itemModified, .itemCreated, .mustScanSubDirs, .itemRemoved]).map { fields, flags in FileEvent(FileEvent.Fields(fields), flags: flags, id: 101) }
        expectNoDifference(
            events,
            [FileEvent(path: "/tmp/alpha.log", flags: .itemModified, id: 101, inode: Inode(42), documentIdentifier: 7), nil, FileEvent(path: "/tmp/folder", flags: .mustScanSubDirs, id: 101), nil])
        expectNoDifference(events.map { event in event?.mustScanSubDirs }, [false, nil, true, nil])
    }

    @Test func diffsModificationSnapshotsByChangedEntryAlone() {
        let first = URL(filePath: "/tmp/first")
        let second = URL(filePath: "/tmp/second")
        let third = URL(filePath: "/tmp/third")
        let before: [[URL: Date?]] = [[first: .testEpoch], [second: .testEpoch], [third: nil]]
        let after: [[URL: Date?]] = [[first: .testEpoch], [second: .testEpoch.addingTimeInterval(5)], [third: .testEpoch]]
        let changed = FileEvent.diffModifications(before: before, after: after, files: [first, second, third])
        expectNoDifference(changed, [second, third])
    }

    @Test(.temporaryFolder) func aDescriptorStatesItsWatchThenEveryChangeOfABusyReader() async throws {
        let file = try TemporaryFolder.current.path.appending("server.log")
        let writer = OwnedFileDescriptor(try FileDescriptor.open(file, .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite))
        var changes = try writer.descriptor.changes([.written, .extended, .deleted, .renamed]).makeAsyncIterator()
        #expect(await changes.next(isolation: #isolation) == [])
        try writer.descriptor.writeAll(Data("written while held\n".utf8))
        try file.rename(to: file.removingLastComponent().appending("moved.log"))
        try file.removingLastComponent().appending("moved.log").unlink()
        var seen: FileDescriptor.Changes = []
        while !seen.isSuperset(of: [.written, .renamed, .deleted]), let next = await changes.next(isolation: #isolation) { seen.formUnion(next) }
        #expect(seen.isSuperset(of: [.written, .renamed, .deleted]))
    }

    @Test(.temporaryFolder) func valuesOfAFileComeAtOnceAndAfterEachChangeOfWhatItHolds() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "settings")
        var values = FileEvent.values(of: [file]) { () throws(FileError) in try file.contents() }.makeAsyncIterator()
        #expect(try await values.next(isolation: #isolation)?.get() == .some(nil))
        try Data("first".utf8).write(to: file)
        #expect(try await values.next(isolation: #isolation)?.get() == Data("first".utf8))
        try Data("first".utf8).write(to: file)
        try Data("second".utf8).write(to: file)
        #expect(try await values.next(isolation: #isolation)?.get() == Data("second".utf8))
    }

    @Test(.temporaryFolder) func aPackageHoldingADanglingSymlinkReportsItsWrite() async throws {
        let folder = try TemporaryFolder.current.url
        let package = folder.appending(component: "document.rtfd")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("before".utf8).write(to: package.appending(component: "TXT.rtf"))
        try FileManager.default.createSymbolicLink(at: package.appending(component: "attachment"), withDestinationURL: folder.appending(component: "missing"))
        let (_, written) = await FileEvent.written([package]) { () async throws(Never) in do { try Data("after".utf8).write(to: package.appending(component: "TXT.rtf")) } catch { Issue.record(error) }
        }
        expectNoDifference(try written.get(), [package])
    }
}
