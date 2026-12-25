internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Encoding
internal import Files
internal import Fixtures
internal import Foundation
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
        let failure = await #expect(throws: AggregateError<FileError>.self) {
            try await Lockfile.withLocks([Lockfile(kept), Lockfile(lost)], clock: ImmediateClock()) {
                do { try lost.removeDirectory() } catch { Issue.record(error) }
                _ = await AsyncStream<Never>.makeStream().stream.first { _ in true }
            }
        }
        expectNoDifference(failure?.errors.map { error in error.reason[case: \.lockLost] }, [lost, lost])
        #expect(!FileManager.default.fileExists(atPath: kept.string))
    }

    @Test func aStaleLockHoldingAFileIsRefusedWholeAndTheLocksBeforeItAreReleased() async throws {
        let folder = try TemporaryFolder.current.url
        let (first, lock) = (folder.appending(component: "first.lock"), folder.appending(component: "state.lock"))
        let inside = lock.appending(component: "record")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try Data().write(to: inside)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-60)], ofItemAtPath: lock.path(percentEncoded: false))
        let failure = await #expect(throws: AggregateError<FileError>.self) {
            try await Lockfile.withLocks([lock, first].map { file in Lockfile(file.filePath) }, wallClock: { .testEpoch }, { Issue.record("Entered a lock another process filled") })
        }
        expectNoDifference(failure?.first.reason[case: \.system]?.0, .directoryNotEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() == ["state.lock", "state.lock/record"])
    }

    @Test(arguments: [(10.0, 1), (10.5, 0)]) func anAbandonedLockIsTakenOnceOlderThanItsStaleAge(age: TimeInterval, refusals: Int) async throws {
        let lock = try TemporaryFolder.current.url.appending(component: "held.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch], ofItemAtPath: lock.path(percentEncoded: false))
        let lockfile = Lockfile(lock.filePath, policy: .init(stale: .seconds(10)))
        let taken = await Result { () async throws(AggregateError<FileError>) in
            try await Lockfile.withLocks([lockfile], clock: TestClock(), wallClock: { .testEpoch.addingTimeInterval(age) }, {}).released == nil
        }
        expectNoDifference(taken[case: \.failure]?.errors.compactMap { error in error.reason[case: \.alreadyLocked] } ?? [], Array(repeating: lock.filePath, count: refusals))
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
                    }.outcome.get()
                }
            }
            try await group.waitForAll()
        }
        #expect(try String(contentsOf: count, encoding: .utf8) == "24")
    }

    @Test func aFailureOfTheWorkReturnsAndReleasesTheLock() async throws {
        let lock = try TemporaryFolder.current.url.appending(component: "work.lock")
        let result = try await Lockfile.withLocks([Lockfile(lock.filePath)], clock: TestClock()) { () async throws(WorkError) -> Int in throw WorkError() }
        expectNoDifference(result.outcome, .failure(WorkError()))
        #expect(result.released == nil)
        #expect(!FileManager.default.fileExists(atPath: lock.path(percentEncoded: false)))
    }
}
