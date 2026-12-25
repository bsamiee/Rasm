import Clocks
import CustomDump
import Dispatch
import Encoding
import Files
import Fixtures
import Foundation
import System
import TestSupport
import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct WorkError: Error, Equatable {}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryDirectory, .timeLimit(.minutes(1))) struct LockfileTests {
    @Test func heartbeatFailureStillReleasesTheLocksItUpdated() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let (kept, lost) = (folder.appending(component: "kept.lock"), folder.appending(component: "lost.lock"))
        let (removal, removed) = AsyncStream<Never>.makeStream()
        let clock = ScheduledClock { _ in
            var signal = removal.makeAsyncIterator()
            _ = await signal.next(isolation: #isolation)
        }
        let policy = Lockfile.Policy(stale: .seconds(2))
        let epoch = { @Sendable in Date.testEpoch }
        let failure = await #expect(throws: AggregateError<FileError>.self) {
            _ = try await Lockfile.withLocks([Lockfile(kept, policy: policy), Lockfile(lost, policy: policy)], clock: clock, wallClock: epoch) {
                do { try FileManager.default.removeItem(at: lost) } catch {
                    Issue.record(error)
                    return
                }
                removed.finish()
                _ = await Result(catching: Task.waitForCancellation)
            }
        }
        let errors = try #require(failure?.errors)
        let lostURLs: [URL?] = errors.map { error in
            switch error.reason {
            case .lockLost(let url): url
            default: nil
            }
        }
        expectNoDifference(lostURLs, [lost, lost])
        #expect(!FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)))
    }

    @Test func staleTakeoverLeavesADirectoryWithContentsWhole() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let lock = folder.appending(component: "state.lock")
        let inside = lock.appending(component: "record")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try Data().write(to: inside)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-60)], ofItemAtPath: lock.path(percentEncoded: false))
        let outcome = await Result { () async throws(AggregateError<FileError>) in try await Lockfile.withLocks([Lockfile(lock)], clock: ImmediateClock(), wallClock: { .testEpoch }) {} }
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

    @Test(arguments: [nil, DispatchSource.FileSystemEvent.delete.rawValue]) func waiterAcquiresAfterReleaseWithEitherRegistrationOrDeletion(event: UInt?) async throws {
        let folder = try #require(TemporaryDirectory.current)
        let lock = folder.appending(component: "held.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch], ofItemAtPath: lock.path(percentEncoded: false))
        let (waits, waiting) = AsyncStream<Void>.makeStream()
        let (events, emitEvent) = AsyncStream<UInt?>.makeStream()
        async let holder: Void = {
            defer { emitEvent.finish() }
            switch await waits.first(where: { _ in true }) {
            case .some:
                try FileManager.default.removeItem(at: lock)
                emitEvent.yield(event)
            case nil: break
            }
        }()
        let result = try await Lockfile.withLocks(
            [Lockfile(lock, policy: .init(stale: .seconds(3600)))], within: .seconds(3600), clock: TestClock(), wallClock: { .testEpoch },
            releaseEvents: { _ in
                waiting.yield()
                waiting.finish()
                return events
            }, { 42 })
        try await holder
        expectNoDifference(result.outcome, .success(42))
        _ = result.released.map { failure in Issue.record(failure) }
        #expect(!FileManager.default.fileExists(atPath: lock.path(percentEncoded: false)))
    }

    @Test func bodyFailureReturnsInOutcomeWhileReleasingLocks() async throws {
        let folder = try #require(TemporaryDirectory.current)
        let lock = folder.appending(component: "work.lock")
        let result = try await Lockfile.withLocks([Lockfile(lock)], clock: TestClock(), wallClock: { .testEpoch }, { () async throws(WorkError) -> Int in throw WorkError() })
        expectNoDifference(result.outcome, .failure(WorkError()))
        _ = result.released.map { failure in Issue.record(failure) }
        #expect(!FileManager.default.fileExists(atPath: lock.path(percentEncoded: false)))
    }
}
