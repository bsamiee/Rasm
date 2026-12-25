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
    @Test func parsesExtendedEventBatchesAndSkipsEntriesWithoutAPath() {
        let entries: [[String: Any]] = [
            [kFSEventStreamEventExtendedDataPathKey: "/tmp/alpha.log", kFSEventStreamEventExtendedFileIDKey: UInt64(42), kFSEventStreamEventExtendedDocIDKey: 7],
            [kFSEventStreamEventExtendedFileIDKey: UInt64(99)], [kFSEventStreamEventExtendedDataPathKey: "/tmp/rescan"]
        ]
        let flags: [FSEventStreamEventFlags] = [
            FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified), FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated), FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        ]
        let ids: [FSEventStreamEventId] = [101, 102, 103]
        let parsed = FileEvent.parseBatch(entries: entries, flags: flags, ids: ids).compactMap { $0.resolved() }
        expectNoDifference(
            parsed,
            [
                FileEvent(url: URL(filePath: "/tmp/alpha.log"), flags: .itemModified, id: 101, inode: Inode(42), documentIdentifier: 7),
                FileEvent(url: URL(filePath: "/tmp/rescan"), flags: .mustScanSubDirs, id: 103, inode: nil, documentIdentifier: nil)
            ])
        expectNoDifference(parsed.map(\.mustScanSubDirs), [false, true])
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

    @Test(.temporaryDirectory) func writesOnAHeldDescriptorArriveBeforeItCloses() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let file = folder.appending(component: "server.log")
        try Data().write(to: file)
        let reader = try FileDescriptor.open(file.filePath, .readOnly, options: .closeOnExec)
        let stream = try reader.closeAfter { try FileEvent.events(of: reader, eventMask: [.write, .extend, .delete, .rename]) }
        let writer = try FileDescriptor.open(file.filePath, .writeOnly, options: [.append, .closeOnExec])
        defer { do { try writer.close() } catch { Issue.record(error) } }
        var events = stream.makeAsyncIterator()
        let registered = await events.next(isolation: #isolation)
        expectNoDifference(registered, .some(nil))
        _ = try writer.writeAll(Data("written while held\n".utf8))
        let writtenMask = try #require(await events.next(isolation: #isolation).flatMap(\.self))
        let written = DispatchSource.FileSystemEvent(rawValue: writtenMask)
        let touched: DispatchSource.FileSystemEvent = [.write, .extend]
        let reported: Bool = !written.isDisjoint(with: touched)
        #expect(reported)
    }

    @Test(.temporaryDirectory) func aDanglingSymlinkIsPresent() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let lock = folder.appending(component: "file.lock")
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: folder.appending(component: "holder"))
        var presence = FileEvent.presence(of: lock).makeAsyncIterator()
        #expect(try #require(try await presence.next(isolation: #isolation)).get())
    }

    @Test(.temporaryDirectory) func aPackageHoldingADanglingSymlinkReportsItsWrite() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let package = folder.appending(component: "document.rtfd")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("before".utf8).write(to: package.appending(component: "TXT.rtf"))
        try FileManager.default.createSymbolicLink(at: package.appending(component: "attachment"), withDestinationURL: folder.appending(component: "missing"))
        let (_, written) = await FileEvent.written([package]) { () async throws(Never) in do { try Data("after".utf8).write(to: package.appending(component: "TXT.rtf")) } catch { Issue.record(error) }
        }
        expectNoDifference(try written.get(), [package])
    }
}
