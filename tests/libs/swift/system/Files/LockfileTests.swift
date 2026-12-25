internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Files
internal import Fixtures
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct WorkError: Error, Equatable {}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct LockfileTests {
    @Test func aLockLostDuringTheWorkEndsItAndTheOthersAreReleased() async throws {
        let folder = try TemporaryFolder.current.path
        let (kept, lost) = (folder.appending("kept.lock"), folder.appending("lost.lock"))
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(kept), Lockfile(lost)], clock: ImmediateClock()) {
                do { try lost.removeDirectory() } catch { Issue.record(error) }
                _ = await AsyncStream<Never>.makeStream().stream.first { _ in true }
            }
        }
        expectNoDifference(failure?.errors.map { error in error[case: \.lockLost] }, [lost, lost])
        #expect(!FileManager.default.fileExists(atPath: kept.string))
    }

    @Test func aStaleLockHoldingAFileIsRefusedWholeAndTheLocksBeforeItAreReleased() async throws {
        let folder = try TemporaryFolder.current.url
        let (first, lock) = (folder.appending(component: "first.lock"), folder.appending(component: "state.lock"))
        let inside = lock.appending(component: "record")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try Data().write(to: inside)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-60)], ofItemAtPath: lock.path(percentEncoded: false))
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([lock, first].map { file in Lockfile(file.filePath) }, wallClock: { .testEpoch }, { Issue.record("Entered a lock another process filled") })
        }
        expectNoDifference(failure?.errors.first?[case: \.system]?.0, .directoryNotEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() == ["state.lock", "state.lock/record"])
    }

    @Test(arguments: [(10.0, 1), (10.5, 0)]) func anAbandonedLockIsTakenOnceOlderThanItsStaleAge(age: TimeInterval, refusals: Int) async throws {
        let lock = try TemporaryFolder.current.url.appending(component: "held.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch], ofItemAtPath: lock.path(percentEncoded: false))
        let lockfile = Lockfile(lock.filePath, policy: .init(stale: .seconds(10)))
        let taken = await Result { () async throws(FileError) in
            try await Lockfile.withLocks([lockfile], clock: TestClock(), wallClock: { .testEpoch.addingTimeInterval(age) }) { () async throws(FileError) in true }
        }
        expectNoDifference(taken[case: \.failure]?.errors.compactMap { error in error[case: \.alreadyLocked] } ?? [], Array(repeating: lock.filePath, count: refusals))
    }

    @Test func contendersHoldTheLockOneAtATimeAndMissNoRelease() async throws {
        let folder = try TemporaryFolder.current.url
        let count = folder.appending(component: "count")
        try Data("0".utf8).write(to: count)
        let lock = Lockfile(folder.appending(component: "count.lock").filePath, policy: .init(stale: .seconds(3600)))
        try await withThrowingTaskGroup { group in
            (0..<24).forEach { _ in
                group.addTask {
                    try await Lockfile.withLocks([lock], within: .seconds(1), clock: TestClock()) {
                        let held = try Int(String(contentsOf: count, encoding: .utf8)) ?? 0
                        await Task.yield()
                        try Data(String(held + 1).utf8).write(to: count)
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try String(contentsOf: count, encoding: .utf8) == "24")
    }

    @Test func aFailureOfTheWorkIsThrownAndReleasesTheLock() async throws {
        let lock = try TemporaryFolder.current.path.appending("work.lock")
        await #expect(throws: WorkError()) { try await Lockfile.withLocks([Lockfile(lock)], clock: TestClock()) { throw WorkError() } }
        #expect(try lock.url.status() == nil)
    }

    @Test func aFailureOfTheWorkComesBesideTheOneOfItsRelease() async throws {
        let lock = try TemporaryFolder.current.path.appending("work.lock")
        let typed = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(lock)], clock: TestClock()) { () async throws(FileError) in
                try lock.url.remove()
                throw .invalidPath(lock.url)
            }
        }
        let untyped = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(lock)], clock: TestClock()) {
                try lock.url.remove()
                throw WorkError()
            }
        }
        expectNoDifference([typed, untyped].map { failure in failure?.errors.map { error in error[case: \.lockLost] } }, [[nil, lock], [nil, lock]])
        expectNoDifference(typed?.errors.first?.is(\.invalidPath), true)
        expectNoDifference(untyped?.errors.first?.is(\.foundation), true)
    }

    @Test func aLockIsRenewedForAsLongAsItsWorkRunsAfterItsCallerLeft() async throws {
        let lock = Lockfile(try TemporaryFolder.current.path.appending("work.lock"), policy: .init(stale: .seconds(10), update: .seconds(5)))
        let (renewals, renewed) = AsyncStream<Duration>.makeStream()
        let clock = HeldClock { pause in renewed.yield(pause) }
        let (started, finished) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let holder = Task {
            try await Lockfile.withLocks([lock], clock: clock) {
                await withTaskCancellationShield {
                    started.resolve()
                    _ = await finished.outcome()
                }
            }
        }
        _ = await started.outcome()
        holder.cancel()
        let before = await renewals.prefix(3).reduce(0) { count, _ in count + 1 }
        expectNoDifference(before, 3)
        #expect(try lock.path.url.status() != nil)
        finished.resolve()
        try await holder.value
        #expect(try lock.path.url.status() == nil)
    }

    @Test func aStaleLockThatCannotBeTakenYetIsAskedForOncePerRenewal() async throws {
        let path = try TemporaryFolder.current.path.appending("held.lock")
        try FileManager.default.createDirectory(at: path.url, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch], ofItemAtPath: path.string)
        let holder = OwnedFileDescriptor(try FileDescriptor.open(path, .readOnly, options: .directory))
        #expect(try holder.descriptor.tryLock(.exclusive))
        let attempts = Atomic(0)
        let wallClock = { @Sendable in
            attempts.add(1, ordering: .relaxed)
            return Date.testEpoch.addingTimeInterval(60)
        }
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .seconds(10), update: .seconds(5)))], within: .seconds(20), clock: HeldClock(), wallClock: wallClock) {}
        }
        expectNoDifference(failure?[case: \.alreadyLocked], path)
        expectNoDifference(attempts.load(ordering: .relaxed), 5)
    }
}
