internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.FSEvents
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Files

// --- [FIXTURES] ------------------------------------------------------------------------

private let archive = FileEvent.History(id: 40, scope: .host(["/a": UUID(), "/b": UUID()]), exclusions: ["/a/skip"], selfEvents: .ignore)

private struct Deliveries: Sendable {
    let watcher: FileEvent.Watcher
    let retired = Deferred<Void, Never>()
    let continuation: ThrowingStream<FileEvent.Delivery, FileError>.Continuation
    private let roots: [FilePath]

    init(of roots: [FilePath] = []) {
        let (stream, continuation) = ThrowingStream<FileEvent.Delivery, FileError>.makeStream()
        continuation.onTermination = { [retired] _ in retired.resolve() }
        (self.continuation, self.roots) = (continuation, roots)
        watcher = FileEvent.Watcher(deliveries: stream, flush: {}, cancel: { continuation.finish() })
    }

    func send(_ ordinal: UInt64, _ batch: FileEvent.Batch) { continuation.yield(.init(ordinal: ordinal, batch: batch, roots: roots)) }
    func open() { send(0, .init(events: [], needsRescan: true, history: nil)) }
    func change(_ ordinal: UInt64, at path: FilePath) { send(ordinal, .init(events: [.init(path: path, flags: .itemModified, id: ordinal)], needsRescan: false, history: nil)) }
}

private final class Attachment: Sendable {
    let retired = Deferred<Void, Never>()
    let retirements = Atomic(0)
    private let attached = Deferred<FileEvent.Stream, Never>()

    func watcher(flush: @escaping @Sendable () -> Void = {}) -> FileEvent.Watcher {
        FileEvent.events(.host([.temporaryDirectory], excluding: [])) { [self] _, _, _, _, owner throws(FileError) in
            attached.resolve(owner)
            return .init(
                flush: flush,
                retire: { [self] in
                    retirements.add(1, ordering: .relaxed)
                    retired.resolve()
                })
        }
    }

    func publish(_ id: FSEventStreamEventId) async throws { try await publish(.init(events: [.init(path: "/a/file", flags: .itemCreated, id: id)], needsRescan: false, history: nil)) }
    func publish(_ batch: FileEvent.Batch, departed: Bool = false) async throws { try await attached.value().publish(batch, departed: departed) }
}

private func fields(_ path: String) -> FileEvent.Fields { FileEvent.Fields([kFSEventStreamEventExtendedDataPathKey: path]) }

private func retarget(_ link: FilePath, to target: FilePath) throws {
    _ = try FileError.ifPresent { try link.unlink() }
    try FileManager.default.createSymbolicLink(at: link.url, withDestinationURL: target.url)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct FileEventTests {

    // --- [OBSERVATION]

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

    @Test(.temporaryFolder) func aDescriptorStatesItsWatchThenEveryChangeOfABusyReader() async throws {
        let file = try TemporaryFolder.current.path.appending("server.log")
        let writer = OwnedFileDescriptor(try FileDescriptor.open(file, .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite))
        let watch = try writer.descriptor.duplicate(minimum: 0).watch([.written, .extended, .deleted, .renamed])
        defer { await watch.end() }
        #expect(await watch.changes.first { _ in true } == [])
        try writer.descriptor.writeAll(Data("written while held\n".utf8))
        let moved = file.removingLastComponent().appending("moved.log")
        try file.rename(to: moved)
        try moved.unlink()
        let seen = await watch.changes.reductions(FileDescriptor.Changes()) { seen, next in seen.union(next) }.first { $0.isSuperset(of: [.written, .renamed, .deleted]) }
        #expect(seen != nil)
    }

    @Test(.temporaryFolder, arguments: [FileEvent.SelfEvents.include, .ignore]) func eventsOfItsOwnProcessArriveUnlessIgnored(policy: FileEvent.SelfEvents) async throws {
        let folder = try TemporaryFolder.current.url
        let watcher = FileEvent.events(of: [folder], selfEvents: policy)
        defer { watcher.cancel() }
        let arrivals = watcher.reductions((count: 0, names: Set<String>())) { seen, batch in (count: seen.count + 1, names: seen.names.union(batch.events.compactMap(\.path.lastComponent?.string))) }
        var iterator = arrivals.filter { $0.count == 1 || $0.names.contains("other") }.makeAsyncIterator()
        _ = try #require(try await iterator.next())
        try Data().write(to: folder.appending(component: "own"))
        let other = folder.appending(component: "other").path(percentEncoded: false)
        await #expect(processExitsWith: .success) { [other = other as String] in try Data().write(to: URL(filePath: other)) }
        let names = try #require(try await iterator.next()?.names)
        #expect(names.contains("other"))
        #expect(names.contains("own") == (policy == .include))
    }

    // --- [MODIFICATIONS]

    @Test func diffsModificationSnapshotsByChangedEntryAlone() {
        let first = URL(filePath: "/tmp/first")
        let second = URL(filePath: "/tmp/second")
        let third = URL(filePath: "/tmp/third")
        let before: [[URL: Date?]] = [[first: .testEpoch], [second: .testEpoch], [third: nil]]
        let after: [[URL: Date?]] = [[first: .testEpoch], [second: .testEpoch.addingTimeInterval(5)], [third: .testEpoch]]
        let changed = FileEvent.diffModifications(before: before, after: after, files: [first, second, third])
        expectNoDifference(changed, [second, third])
    }

    @Test(.temporaryFolder) func reportsTheFilesItsWorkWroteOrCreatedAlone() async throws {
        let folder = try TemporaryFolder.current.url
        let (package, added, untouched) = (folder.appending(component: "document.rtfd"), folder.appending(component: "new.rtf"), folder.appending(component: "old.rtf"))
        let document = package.appending(component: "TXT.rtf")
        try [document, untouched].forEach { file in try file.writeAtomically(Data("before".utf8)) }
        try FileManager.default.createSymbolicLink(at: package.appending(component: "attachment"), withDestinationURL: folder.appending(component: "missing"))
        let (_, written) = try await FileEvent.written([package, added, untouched]) { try [document, added].forEach { file in try Data("after".utf8).write(to: file) } }
        expectNoDifference(try written.get(), [package, added])
    }

    @Test(.temporaryFolder) func aFolderItsWorkClosedIsReportedBesideTheValue() async throws {
        let package = try TemporaryFolder.current.path.appending("document.rtfd")
        let inner = package.appending("inner")
        try inner.appending("file").url.writeAtomically(Data())
        defer { #expect(throws: Never.self) { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inner.string) } }
        let (value, written) = try await FileEvent.written([package.url]) {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: inner.string)
            return 7
        }
        #expect(value == 7)
        expectNoDifference(written[case: \.failure]?[case: \.system]?.0, .permissionDenied)
        expectNoDifference(written[case: \.failure]?[case: \.system]?.at, inner)
    }

    // --- [HISTORY]

    @Test func aCursorResumesOnlyTheWatchItWasTakenFrom() {
        func taken(
            id: FSEventStreamEventId = 70, scope: FileEvent.History.Scope = archive.scope, exclusions: Set<FilePath> = archive.exclusions, selfEvents: FileEvent.SelfEvents = archive.selfEvents
        ) -> FileEvent.History { FileEvent.History(id: id, scope: scope, exclusions: exclusions, selfEvents: selfEvents) }
        let resumed = taken().opening(since: archive)
        #expect(!resumed.needsRescan)
        expectNoDifference(resumed.history, archive)
        let others = [taken(id: 39), taken(scope: .host(["/a": UUID(), "/b": UUID()])), taken(scope: .host(["/a": UUID()])), taken(exclusions: []), taken(selfEvents: .include)]
        let restarted = others.map { other in other.opening(since: archive) }
        expectNoDifference(restarted.map { opening in opening.needsRescan ? opening.history : nil }, others.map(Optional.some))
    }

    @Test func aReplayMovesTheCursorToItsLatestEventAndNotToTheMarkerAfterIt() {
        let replay = FileEvent.Batch([(fields("/a/file"), .itemCreated, 38), (fields("/a/file"), .itemModified, 41), (FileEvent.Fields(nil), .historyDone, 70)], roots: ["/a", "/b"], history: archive)
        #expect(!replay.needsRescan)
        expectNoDifference(replay.events.map(\.id), [38, 41, 0])
        expectNoDifference(replay.history?.id, 41)
        expectNoDifference(replay.history?.databases, archive.databases)
    }

    @Test(
        arguments: [
            (.itemCreated, 2, ["/a", "/b"]), (.userDropped, 1, ["/a", "/b"]), (.kernelDropped, 1, ["/a", "/b"]), (.eventIdsWrapped, 1, ["/a", "/b"]), (.mustScanSubDirs, 1, []), (.rootChanged, 1, [])
        ] as [(FileEvent.Flags, UInt64, [FilePath])]) func noCheckpointFollowsALoss(flags: FileEvent.Flags, ordinal: UInt64, rescanned: [FilePath]) async throws
    {
        let roots: [FilePath] = ["/a", "/b"]
        let deliveries = Deliveries(of: roots)
        let lost = FileEvent.Batch([(fields("/a/file"), flags, 43)], roots: roots, history: archive)
        deliveries.send(0, .init(events: [], needsRescan: false, history: archive))
        deliveries.send(ordinal, lost)
        deliveries.send(ordinal + 1, .init([(fields("/b/file"), .itemModified, 44)], roots: roots, history: lost.history))
        deliveries.continuation.finish()
        let batches = try await Array(deliveries.watcher)
        expectNoDifference(batches.map(\.history), [archive, nil, nil])
        expectNoDifference(batches.map(\.needsRescan), [false, true, false])
        expectNoDifference(batches.map { batch in batch.events.map(\.path) }, [[], rescanned + ["/a/file"], ["/b/file"]])
    }

    @Test func aRecordWithoutAPathKeepsTheOthersAndRescansTheRoot() {
        let complete: NSDictionary = [kFSEventStreamEventExtendedDataPathKey: "/a/file", kFSEventStreamEventExtendedFileIDKey: UInt64(42), kFSEventStreamEventExtendedDocIDKey: 7]
        let batch = FileEvent.Batch(
            [(FileEvent.Fields(complete), .itemModified, 41), (FileEvent.Fields([kFSEventStreamEventExtendedFileIDKey: UInt64(99)]), .itemModified, 41)], roots: ["/a"], history: archive)
        #expect(batch.needsRescan)
        #expect(batch.history == nil)
        expectNoDifference(
            batch.events, [.init(path: "/a", flags: [.mustScanSubDirs, .userDropped], id: 0), .init(path: "/a/file", flags: .itemModified, id: 41, inode: Inode(42), documentIdentifier: 7)])
    }

    // --- [WATCHERS]

    @Test(arguments: [(8, .zero, [true, false, false]), (9, .zero, [false, true, false]), (0, .seconds(-1), [false, false, true])] as [(Int, Duration, [Bool])]) func aRefusedStartIsThrownOnce(
        excluded: Int, latency: Duration, reasons: [Bool]
    ) async throws {
        let exclusions = (0..<excluded).map { index in URL.temporaryDirectory.appending(component: "excluded-\(index)") }
        let watcher = FileEvent.events(.host([.temporaryDirectory], excluding: exclusions), latency: latency) { watch, _, _, _, _ throws(FileError) in throw .watchFailed(watch.roots) }
        var iterator = watcher.makeAsyncIterator()
        let failure = await #expect(throws: FileError.self) { _ = try await iterator.next() }
        expectNoDifference(failure.map { failure in [failure.is(\.watchFailed), failure.is(\.exclusionFailed), failure.is(\.system)] }, reasons)
        let ending = try await iterator.next()
        #expect(ending == nil)
    }

    @Test func aWatchOfNoFilesEndsQuietly() async throws {
        var iterator = FileEvent.events(of: []).makeAsyncIterator()
        let ending = try await iterator.next()
        #expect(ending == nil)
    }

    @Test func aDepartedVolumeSendsOneRescanAndEndsItsWatch() async throws {
        let attachment = Attachment()
        let watcher = attachment.watcher()
        let volume = FileEvent.History(id: 40, scope: .volume(root: "root", database: UUID(), identifier: UUID()), exclusions: [], selfEvents: .include)
        var iterator = watcher.makeAsyncIterator()
        _ = try await iterator.next()
        try await attachment.publish(.init([(fields("root"), .unmount, 42)], roots: ["/volume/root"], mount: "/volume", history: volume, departed: true), departed: true)
        let last = try await iterator.next()
        expectNoDifference(last?.events.map(\.path), ["/volume/root", "/volume/root"])
        expectNoDifference(last?.events.map { event in event.flags.contains(.rootChanged) }, [true, false])
        expectNoDifference(last?.needsRescan, true)
        #expect(last?.history == nil)
        let ending = try await iterator.next()
        #expect(ending == nil)
        try await attachment.retired.value()
        #expect(attachment.retirements.load(ordering: .relaxed) == 1)
    }

    @Test func aWatchCancelledDuringItsFlushRetiresAndDeliversNothingMore() async throws {
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let attachment = Attachment()
        let watcher = attachment.watcher {
            entered.resolve()
            _ = release.wait()
        }
        var iterator = watcher.makeAsyncIterator()
        _ = try await iterator.next()
        let flushing = Task { await watcher.flush() }
        defer {
            release.resolve()
            await flushing.value
            #expect(attachment.retirements.load(ordering: .relaxed) == 1)
        }
        try await entered.value()
        watcher.cancel()
        try await attachment.retired.value()
        try await attachment.publish(9)
        #expect(try await iterator.next() == nil)
    }

    @Test func cancellationRetiresAWatchOnceWhileItsIteratorRemainsAlive() async throws {
        let attachment = Attachment()
        let watcher = attachment.watcher()
        var iterator = watcher.makeAsyncIterator()
        #expect(try await iterator.next()?.needsRescan == true)
        watcher.cancel()
        watcher.cancel()
        try await attachment.retired.value()
        try await attachment.publish(9)
        #expect(try await iterator.next() == nil)
        #expect(attachment.retirements.load(ordering: .relaxed) == 1)
    }

    @Test func oneIteratorClaimsAWatchAndItsLastCopyEndsIt() async throws {
        let attachment = Attachment()
        let watcher = attachment.watcher()
        var original: FileEvent.Watcher.AsyncIterator? = watcher.makeAsyncIterator()
        _ = try await original?.next()
        var copy = original
        original = nil
        var rival = watcher.makeAsyncIterator()
        let refused = try await rival.next()
        #expect(refused == nil)
        try await attachment.publish(9)
        let delivered = try await copy?.next()
        expectNoDifference(delivered?.events.map(\.id), [9])
        copy = nil
        try await attachment.retired.value()
        #expect(attachment.retirements.load(ordering: .relaxed) == 1)
        extendLifetime(watcher)
    }

    @Test(arguments: [false, true]) func aDroppedWatcherDeliversOnlyToALiveIterator(claimed: Bool) async throws {
        let attachment = Attachment()
        var watcher: FileEvent.Watcher? = attachment.watcher()
        var iterator = claimed ? watcher?.makeAsyncIterator() : nil
        watcher = nil
        try await attachment.publish(9)
        let batches = [try await iterator?.next(), try await iterator?.next()]
        expectNoDifference(batches.map { batch in batch?.events.first?.id }, [nil, claimed ? 9 : nil])
        iterator = nil
        try await attachment.retired.value()
    }

    // --- [VALUES]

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

    @Test func equalValuesAreLeftOutUnlessAFailureStoodBetweenThem() async {
        let file: FilePath = "/a/settings"
        let deliveries = Deliveries()
        deliveries.open()
        let answers: [Result<String, Errno>] = [.success("A"), .success("A"), .failure(.ioError), .failure(.ioError), .success("A"), .success("B")]
        let reads = Atomic(0)
        let values = FileEvent.values(
            of: [file.url], registering: { _ in deliveries.watcher },
            { () throws(Errno) in
                let index = reads.add(1, ordering: .relaxed).oldValue
                switch index + 1 {
                case answers.count: deliveries.continuation.finish(throwing: .watchFailed([file]))
                case let next: deliveries.change(UInt64(next), at: file)
                }
                return try answers[index].get()
            })
        let received = await Array(values.results())
        expectNoDifference(received.compactMap { item in item[case: \.success] }, [.success("A"), .failure(.ioError), .failure(.ioError), .success("A"), .success("B")])
        expectNoDifference(received.last?[case: \.failure]?[case: \.watchFailed], [file])
    }

    @Test(.temporaryFolder) func aLinkRetargetedWhileItsWatchStartsIsFollowedToItsLastTarget() async throws {
        let folder = try TemporaryFolder.current.url.canonical().localPath
        let link = folder.appending("link")
        let targets = ["a/file", "b/file", "outside/c/file"].map { name in folder.appending(name) }
        try targets.enumerated().forEach { index, target in try target.url.writeAtomically(Data([UInt8(index)])) }
        try retarget(link, to: targets[0])
        let sessions = targets.map { _ in Deliveries() }
        let registered = Mutex<[URL]>([])
        let reads = Atomic(0)
        let values = FileEvent.values(
            of: [link.url],
            registering: { roots in
                let index = registered.withLock { registered in
                    registered.append(contentsOf: roots.suffix(1))
                    return registered.count - 1
                }
                #expect(throws: Never.self) { try targets.dropFirst(index + 1).prefix(1).forEach { target in try retarget(link, to: target) } }
                sessions[index].open()
                return sessions[index].watcher
            },
            {
                let contents = try link.url.contents()
                let turn = reads.add(1, ordering: .relaxed).newValue
                switch turn {
                case 1:
                    let last = try #require(targets.last)
                    try Data([7]).write(to: last.url)
                    sessions.last?.change(1, at: last)
                default: ()
                }
                return contents
            })
        let received = try await Array(values.prefix(2).map { try $0.get() })
        expectNoDifference(received, [Data([2]), Data([7])])
        expectNoDifference(registered.withLock(\.self), targets.map { target in target.removingLastComponent().url })
        try await sessions.async.forEach { session in try await session.retired.value() }
    }

    @Test(.temporaryFolder) func aConsumerCancelledBetweenTwoWatchesKeepsNeither() async throws {
        let folder = try TemporaryFolder.current.url.canonical().localPath
        let (link, first, second) = (folder.appending("link"), folder.appending("first"), folder.appending("second"))
        try retarget(link, to: first)
        let sessions = [Deliveries(), Deliveries()]
        sessions[0].open()
        let replaced = Deferred<Void, Never>()
        let registrations = Atomic(0)
        let values = FileEvent.values(
            of: [link.url],
            registering: { _ in
                let index = registrations.add(1, ordering: .relaxed).oldValue
                (index == 1 ? replaced : nil)?.resolve()
                return sessions[index].watcher
            },
            {
                try retarget(link, to: second)
                sessions[0].change(1, at: link)
                return 7
            })
        let consumer = Task { try await values.reduce(0) { count, _ in count + 1 } }
        _ = await replaced.outcome()
        consumer.cancel()
        let received = try await consumer.value
        try Task.checkCancellation()
        #expect(received == 1)
        try await sessions.async.forEach { session in try await session.retired.value() }
    }

    @Test func aValueReadPastTheCancellationOfItsConsumerIsDiscarded() async throws {
        let deliveries = Deliveries()
        let (reading, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let values = FileEvent.values(
            of: [URL(filePath: "/a/settings")], registering: { _ in deliveries.watcher },
            {
                reading.resolve()
                _ = await release.wait()
                return 7
            })
        deliveries.open()
        let consumer = Task { try await values.first { _ in true } }
        _ = await reading.outcome()
        consumer.cancel()
        release.resolve()
        let received = try await consumer.value
        try Task.checkCancellation()
        #expect(received == nil)
    }
}
