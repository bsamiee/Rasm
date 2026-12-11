import Clocks
import CustomDump
import Errors
import Files
import Foundation
import System
import TestSupport
import Testing

// --- [ERRORS] --------------------------------------------------------------------------

private struct WorkError: Error, Equatable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
struct LockfileTests {
    @Test
    func heartbeatFailureStillReleasesTheLocksItUpdated() async throws {
        try await withTemporaryDirectory { folder in
            let clock = TestClock()
            let (kept, lost) = (folder.appending(component: "kept.lock"), folder.appending(component: "lost.lock"))
            let task = Task { () async -> Result<(outcome: Result<Void, WorkError>, released: AggregateError<DomainError<FileReason>>?), AggregateError<DomainError<FileReason>>> in
                await Result { () async throws(AggregateError<DomainError<FileReason>>) in
                    try await Lockfile.withLocks(
                        [Lockfile(kept, stale: .seconds(2)), Lockfile(lost, stale: .seconds(2))],
                        clock: clock,
                        wallClock: { .testEpoch },
                    ) { () async throws(WorkError) in
                        do { try FileManager.default.removeItem(at: lost) } catch { Issue.record(error) }
                        _ = await Result { () async throws(CancellationError) in try await NeverCompleting.wait() }
                    }
                }
            }
            await Task.yield()
            await clock.advance(by: .seconds(1))
            let outcome = await task.value
            guard case .failure(let aggregate) = outcome, case .lockLost = aggregate.first.reason else {
                Issue.record("withLocks ended with \(outcome)")
                return
            }
            #expect(!aggregate.remaining.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)))
        }
    }

    @Test
    func staleTakeoverLeavesADirectoryWithContentsWhole() async throws {
        try await withTemporaryDirectory { folder in
            let lock = folder.appending(component: "state.lock")
            let inside = lock.appending(component: "record")
            try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
            try Data().write(to: inside)
            try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-60)], ofItemAtPath: lock.path(percentEncoded: false))
            let outcome = await Result { () async throws(AggregateError<DomainError<FileReason>>) in
                try await Lockfile.withLocks([Lockfile(lock)], clock: ImmediateClock(), wallClock: { .testEpoch }) { () async throws(WorkError) in }
            }
            guard case .failure(let aggregate) = outcome, case .system(.directoryNotEmpty) = aggregate.first.reason else {
                Issue.record("withLocks ended with \(outcome)")
                return
            }
            #expect(FileManager.default.fileExists(atPath: inside.path(percentEncoded: false)))
        }
    }

    @Test
    func waiterAcquiresOnTheReleaseOfTheHolderBeforeItsDeadline() async throws {
        try await withTemporaryDirectory { folder in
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
                [Lockfile(lock, stale: .seconds(3600))],
                within: .seconds(3600),
                clock: TestClock(),
                wallClock: { .testEpoch },
                releaseEvents: { _ throws(Errno) in
                    waiting.yield()
                    waiting.finish()
                    emitEvent.yield(nil)
                    return events
                },
            ) { () async throws(WorkError) -> Int in
                42
            }
            try await holder.value
            expectNoDifference(result.outcome, .success(42))
            expectNoDifference(result.released, nil)
            #expect(!FileManager.default.fileExists(atPath: lock.path(percentEncoded: false)))
        }
    }

    @Test
    func bodyFailureReturnsInOutcomeWhileReleasingLocks() async throws {
        try await withTemporaryDirectory { folder in
            let lock = folder.appending(component: "work.lock")
            let result = try await Lockfile.withLocks(
                [Lockfile(lock)],
                clock: ImmediateClock(),
                wallClock: { .testEpoch },
            ) { () async throws(WorkError) -> Int in
                throw WorkError()
            }
            expectNoDifference(result.outcome, .failure(WorkError()))
            expectNoDifference(result.released, nil)
            #expect(!FileManager.default.fileExists(atPath: lock.path(percentEncoded: false)))
        }
    }
}
