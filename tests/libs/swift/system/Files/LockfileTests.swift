internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Files

// --- [FIXTURES] ------------------------------------------------------------------------

private final class ReadingClock: Clock {
    let minimumResolution = Duration.zero
    private let time = ContinuousClock().systemEpoch
    private let onRead: @Sendable () -> Void

    init(onRead: @escaping @Sendable () -> Void) { self.onRead = onRead }

    var now: ContinuousClock.Instant {
        onRead()
        return time
    }

    func sleep(until _: ContinuousClock.Instant, tolerance _: Duration?) async throws { try await Task.waitForCancellation() }
}

private func abandon(_ lock: FilePath) throws {
    try lock.url.createDirectory()
    try FileManager.default.setAttributes([.modificationDate: Date.testEpoch], ofItemAtPath: lock.string)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct LockfileTests {

    // --- [ACQUISITION]

    @Test func aStaleLockHoldingAFileIsRefusedWholeAndTheLocksBeforeItAreReleased() async throws {
        let folder = try TemporaryFolder.current.url
        let (first, lock) = (folder.appending(component: "first.lock"), folder.appending(component: "state.lock"))
        let inside = lock.appending(component: "record")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        try Data().write(to: inside)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-60)], ofItemAtPath: lock.path(percentEncoded: false))
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([lock, first].map { file in Lockfile(try file.localPath) }, wallClock: { .testEpoch }, { Issue.record("Entered a lock another process filled") })
        }
        expectNoDifference(failure?.errors.first?[case: \.system]?.0, .directoryNotEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() == ["state.lock", "state.lock/record"])
        try await Lockfile.withLocks([Lockfile(first.localPath)], clock: TestClock()) {}
    }

    @Test(arguments: [(10.0, 1), (10.5, 0)]) func anAbandonedLockIsTakenOnceOlderThanItsStaleAge(age: TimeInterval, refusals: Int) async throws {
        let path = try TemporaryFolder.current.path.appending("held.lock")
        try abandon(path)
        let taken = await Result { () async throws(FileError) in
            try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .seconds(10)))], clock: TestClock(), wallClock: { .testEpoch.addingTimeInterval(age) }) { () async throws(FileError) in
                true
            }
        }
        expectNoDifference(taken[case: \.failure]?.errors.compactMap { error in error[case: \.alreadyLocked] } ?? [], Array(repeating: path, count: refusals))
    }

    @Test func contendersHoldTheLockOneAtATimeAndMissNoRelease() async throws {
        let folder = try TemporaryFolder.current.url
        let count = folder.appending(component: "count")
        try Data("0".utf8).write(to: count)
        let lock = Lockfile(try folder.appending(component: "count.lock").localPath, policy: .init(stale: .seconds(3600)))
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

    @Test func aZeroStaleAgeAdmitsAFreeName() async throws {
        let path = try TemporaryFolder.current.path.appending("free.lock")
        let held = try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .zero))], clock: TestClock()) { try path.url.status() != nil }
        #expect(held)
        #expect(try path.url.status() == nil)
    }

    @Test(arguments: [(.seconds(Int64.max), nil), (.seconds(Int64.max) + .nanoseconds(1), .overflow)] as [(Duration, Errno?)]) func aWaitPastTheLastInstantIsRefusedBeforeItsLockIsTaken(
        limit: Duration, refusal: Errno?
    ) async throws {
        let path = try TemporaryFolder.current.path.appending("long.lock")
        let outcome = await Result { try await Lockfile.withLocks([Lockfile(path)], within: limit, clock: HeldClock.stopped) { true } }
        expectNoDifference(outcome[case: \.success], refusal == nil ? true : nil)
        expectNoDifference((outcome[case: \.failure] as? FileError)?[case: \.system]?.0, refusal)
    }

    @Test func aStaleLockThatCannotBeTakenYetIsAskedForOncePerRenewal() async throws {
        let path = try TemporaryFolder.current.path.appending("held.lock")
        try abandon(path)
        let holder = OwnedFileDescriptor(try FileDescriptor.open(path, .readOnly, options: .directory))
        defer { extendLifetime(holder) }
        #expect(try holder.descriptor.tryLock(.exclusive))
        let attempts = Recorded<Duration>()
        let clock = HeldClock()
        let start = clock.now
        let wallClock = { @Sendable in
            attempts.append(start.duration(to: clock.now))
            return Date.testEpoch.addingTimeInterval(60)
        }
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .seconds(10), update: .seconds(5)))], within: .seconds(20), clock: clock, wallClock: wallClock) {}
        }
        expectNoDifference(failure?[case: \.alreadyLocked], path)
        expectNoDifference(attempts.elements, [0, 5, 10, 15, 20].map { .seconds($0) })
    }

    @Test func anAttemptAlreadyDueIsMadeWithoutAPause() async throws {
        let path = try TemporaryFolder.current.path.appending("held.lock")
        try abandon(path)
        let pauses = Recorded<Duration>()
        let attempts = Atomic(0)
        let clock = HeldClock { pause in pauses.append(pause) }
        let wallClock = { @Sendable in
            attempts.add(1, ordering: .relaxed)
            clock.advance(by: .seconds(3))
            return Date.testEpoch
        }
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(path, policy: .init(update: .seconds(2)))], within: .seconds(4), clock: clock, wallClock: wallClock) {}
        }
        expectNoDifference(failure?[case: \.alreadyLocked], path)
        #expect(attempts.load(ordering: .relaxed) == 3)
        expectNoDifference(pauses.elements, [])
    }

    @Test func aCancellationThrownByALiveClockEndsTheWait() async throws {
        let path = try TemporaryFolder.current.path.appending("held.lock")
        try abandon(path)
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(path)], within: .seconds(20), clock: HeldClock { _ in throw CancellationError() }, wallClock: { .testEpoch }, {})
        }
        expectNoDifference(failure?.is(\.cancelled), true)
    }

    @Test func anAcquisitionCancelledOnItsWayLeavesNoLock() async throws {
        let path = try TemporaryFolder.current.path.appending("work.lock")
        let claimant = Task {
            let wallClock = { @Sendable in
                Task.cancelCurrent()
                return Date.testEpoch
            }
            _ = try await Lockfile.withLocks([Lockfile(path)], clock: HeldClock.stopped, wallClock: wallClock) { Issue.record("Entered after its cancellation") }
        }
        let failure = await #expect(throws: FileError.self) { try await claimant.value }
        expectNoDifference(failure?.is(\.cancelled), true)
        #expect(try path.url.status() == nil)
    }

    @Test func aFailedReleaseStopsAnAcquisitionWithTimeLeft() async throws {
        let folder = try TemporaryFolder.current.path
        let (taken, held) = (folder.appending("a.lock"), folder.appending("b.lock"))
        try abandon(held)
        let clock = ReadingClock { _ = Result { try taken.removeDirectory() } }
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(held), Lockfile(taken)], within: .seconds(10), clock: clock, wallClock: { .testEpoch }, { Issue.record("Entered beside a held lock") })
        }
        expectNoDifference(failure?.errors.map { error in [error[case: \.alreadyLocked], error[case: \.lockLost]] }, [[held, nil], [nil, taken]])
    }

    // --- [WORK]

    @Test func aFailureOfTheWorkIsThrownAndReleasesTheLock() async throws {
        let lock = try TemporaryFolder.current.path.appending("work.lock")
        await #expect(throws: Refusal()) { try await Lockfile.withLocks([Lockfile(lock)], clock: TestClock()) { throw Refusal() } }
        #expect(try lock.url.status() == nil)
    }

    @Test func aFailureOfTheWorkComesBeforeThoseOfItsReleasesInReverseOrder() async throws {
        let folder = try TemporaryFolder.current.path
        let (first, second) = (folder.appending("a.lock"), folder.appending("b.lock"))
        let locks = [Lockfile(first), Lockfile(second)]
        let typed = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks(locks, clock: TestClock()) { () async throws(FileError) in
                try first.url.remove()
                try second.url.remove()
                throw .invalidPath(first.url)
            }
        }
        let untyped = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks(locks, clock: TestClock()) {
                try first.url.remove()
                try second.url.remove()
                throw Refusal()
            }
        }
        expectNoDifference([typed, untyped].map { failure in failure?.errors.map { error in error[case: \.lockLost] } }, Array(repeating: [nil, second, first], count: 2))
        expectNoDifference(typed?.errors.first?.is(\.invalidPath), true)
        expectNoDifference(untyped?.errors.first?.is(\.foundation), true)
    }

    // --- [RENEWAL]

    @Test func aLockAnotherOwnerReplacedEndsTheWorkAndStaysTheirs() async throws {
        let folder = try TemporaryFolder.current.path
        let (kept, lost) = (folder.appending("kept.lock"), folder.appending("lost.lock"))
        let replacement = Deferred<Stat.Identity, any Error>()
        let keptWhileWorking = Deferred<Bool, any Error>()
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(kept), Lockfile(lost)], clock: ImmediateClock()) {
                replacement.resolve(
                    with: Result { () throws in
                        try lost.removeDirectory()
                        try lost.url.createDirectory()
                        return try lost.stat().identity
                    })
                _ = await Result(catching: Task.waitForCancellation)
                keptWhileWorking.resolve(with: Result { () throws in try kept.url.status() != nil })
            }
        }
        expectNoDifference(failure?.errors.map { error in error[case: \.lockLost] }, [lost, lost])
        #expect(try await keptWhileWorking.wait().get())
        #expect(try kept.url.status() == nil)
        let owner = try await replacement.wait().get()
        #expect(try lost.stat().identity == owner)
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
        defer {
            finished.resolve()
            renewed.finish()
            holder.cancel()
            _ = await holder.result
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

    @Test(arguments: [([("a", 2), ("a", 4)], 2), ([("a", 4), ("a", 2)], 4), ([("a", 4), ("b", 2)], 2)] as [([(name: String, update: Int)], Int)])
    func renewalsCountFromTheAcquisitionThenFromTheLastOneAtTheShortestInterval(updates: [(name: String, update: Int)], interval: Int) async throws {
        let folder = try TemporaryFolder.current.path
        let locks = updates.map { lock in Lockfile(folder.appending(lock.name), policy: .init(stale: .seconds(10), update: .seconds(lock.update))) }
        let (pauses, paused) = AsyncStream<Duration>.makeStream()
        let resumed = Deferred<Void, Never>()
        let clock = HeldClock { pause in
            paused.yield(pause)
            _ = await resumed.outcome()
        }
        let wallClock = { @Sendable in
            clock.advance(by: .seconds(1))
            return Date.testEpoch
        }
        let recorded = try await Lockfile.withLocks(locks, clock: clock, wallClock: wallClock) {
            await pauses.prefix(6).reduce(into: [Duration]()) { recorded, pause in
                clock.advance(by: recorded.isEmpty ? .milliseconds(9500) : .zero)
                recorded.append(pause)
                resumed.resolve()
            }
        }
        expectNoDifference(recorded, [.seconds(interval - 1)] + Array(repeating: .seconds(interval), count: 5))
    }

    @Test(arguments: [(.success(true), nil), (.success(false), .wouldBlock), (.failure(.ioError), .ioError)] as [(Result<Bool, Errno>, Errno?)])
    func aReleaseWaitsOneRenewalForACompetitorAndTriesOnceMore(leaves: Result<Bool, Errno>, refusal: Errno?) async throws {
        let path = try TemporaryFolder.current.path.appending("work.lock")
        let (parked, finish) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let (competitor, bound) = (Deferred<FileDescriptor, Never>(), Deferred<Duration, Never>())
        let clock = HeldClock { pause in
            try await (parked.resolve() ? Deferred<Void, Never>() : nil)?.value()
            bound.resolve(pause)
            try await (leaves.get() ? competitor : nil)?.value().unlock()
        }
        let holder = Task {
            try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .seconds(10), update: .seconds(2)))], clock: clock) {
                _ = await finish.outcome()
                return true
            }
        }
        defer { holder.cancel() }
        _ = await parked.outcome()
        let owner = OwnedFileDescriptor(try FileDescriptor.open(path, .readOnly, options: [.directory, .closeOnExec]))
        defer { extendLifetime(owner) }
        try #require(try owner.descriptor.tryLock(.exclusive))
        competitor.resolve(owner.descriptor)
        finish.resolve()
        let failure = await holder.result[case: \.failure] as? FileError
        expectNoDifference(failure?[case: \.system]?.0, refusal)
        expectNoDifference(failure?[case: \.system]?.at, refusal.map { _ in path })
        #expect(try (path.url.status() == nil) == (refusal == nil))
        #expect(await bound.wait().get() == .seconds(2))
    }
}
