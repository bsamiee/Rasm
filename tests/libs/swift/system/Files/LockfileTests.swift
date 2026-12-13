import Clocks
import CustomDump
import Encoding
import Files
import Foundation
import System
import TestSupport
import Testing
import TestingSupport

// --- [ERRORS] --------------------------------------------------------------------------

private struct WorkError: Error, Equatable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.temporaryDirectory, .timeLimit(.minutes(1))) struct LockfileTests {
    @Test func heartbeatFailureStillReleasesTheLocksItUpdated() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let (kept, lost) = (folder.appending(component: "kept.lock"), folder.appending(component: "lost.lock"))
        let outcome = await Result { () async throws(AggregateError<FileError>) in
            try await Lockfile.withLocks([Lockfile(kept, stale: .seconds(2)), Lockfile(lost, stale: .seconds(2))]) { () async throws(WorkError) in
                do { try FileManager.default.removeItem(at: lost) } catch { Issue.record(error) }
                _ = await Result { () async throws(CancellationError) in try await NeverCompleting.wait() }
            }
        }
        let failure: AggregateError<FileError>? =
            switch outcome {
            case .failure(let aggregate): aggregate
            case .success: nil
            }
        switch (failure, failure?.first.reason) {
        case (let aggregate?, .lockLost):
            #expect(!aggregate.remaining.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)))
        default: Issue.record("withLocks ended with \(outcome)")
        }
    }

    @Test func staleTakeoverLeavesADirectoryWithContentsWhole() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let lock = folder.appending(component: "state.lock")
        let inside = lock.appending(component: "record")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try Data().write(to: inside)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-60)], ofItemAtPath: lock.path(percentEncoded: false))
        let outcome = await Result { () async throws(AggregateError<FileError>) in
            try await Lockfile.withLocks([Lockfile(lock)], clock: ImmediateClock(), wallClock: { .testEpoch }) { () async throws(WorkError) in }
        }
        let reason: FileError.Reason? =
            switch outcome {
            case .failure(let aggregate): aggregate.first.reason
            case .success: nil
            }
        switch reason {
        case .system(.directoryNotEmpty, _): #expect(FileManager.default.fileExists(atPath: inside.path(percentEncoded: false)))
        default: Issue.record("withLocks ended with \(outcome)")
        }
    }

    @Test func waiterAcquiresOnTheReleaseOfTheHolderBeforeItsDeadline() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let lock = folder.appending(component: "held.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch], ofItemAtPath: lock.path(percentEncoded: false))
        let (waits, waiting) = AsyncStream<Void>.makeStream()
        let (events, emitEvent) = AsyncStream<UInt?>.makeStream()
        let holder = Task {
            _ = await waits.first { _ in true }
            try FileManager.default.removeItem(at: lock)
            emitEvent.yield(DispatchSource.FileSystemEvent.delete.rawValue)
            emitEvent.finish()
        }
        let result = try await Lockfile.withLocks(
            [Lockfile(lock, stale: .seconds(3600))], within: .seconds(3600), clock: TestClock(), wallClock: { .testEpoch },
            releaseEvents: { _ throws(Errno) in
                waiting.yield()
                waiting.finish()
                emitEvent.yield(nil)
                return events
            }
        ) { () async throws(WorkError) -> Int in 42 }
        try await holder.value
        expectNoDifference(result.outcome, .success(42))
        expectNoDifference(result.released, nil)
        #expect(!FileManager.default.fileExists(atPath: lock.path(percentEncoded: false)))
    }

    @Test func bodyFailureReturnsInOutcomeWhileReleasingLocks() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let lock = folder.appending(component: "work.lock")
        let result = try await Lockfile.withLocks([Lockfile(lock)], clock: ImmediateClock(), wallClock: { .testEpoch }) { () async throws(WorkError) -> Int in throw WorkError() }
        expectNoDifference(result.outcome, .failure(WorkError()))
        expectNoDifference(result.released, nil)
        #expect(!FileManager.default.fileExists(atPath: lock.path(percentEncoded: false)))
    }
}
