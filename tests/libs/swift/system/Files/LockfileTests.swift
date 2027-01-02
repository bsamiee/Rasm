internal import AsyncAlgorithms
internal import CasePathsCore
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

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct LockfileTests {
    private let folder: FilePath

    init() throws { folder = try TemporaryFolder.current.path }

    private func abandonedLock(_ name: String = "held.lock") throws -> FilePath {
        let path = folder.appending(name)
        try path.url.createDirectory()
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch], ofItemAtPath: path.string)
        return path
    }

    // --- [ACQUISITION]

    @Test func aStaleLockHoldingAFileIsRefusedWholeAndTheLocksBeforeItAreReleased() async throws {
        let preceding = [Lockfile(folder.appending("first.lock")), Lockfile(folder.appending("second.lock"))]
        let lock = folder.appending("state.lock")
        try lock.url.createDirectory()
        try Data().write(to: lock.appending("record").url)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(-60)], ofItemAtPath: lock.string)
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(lock)] + preceding, wallClock: { .testEpoch }, { Issue.record("Entered a lock another process filled") })
        }
        expectNoDifference(failure?.errors.first?[case: \.system]?.0, .directoryNotEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.string).sorted() == ["state.lock", "state.lock/record"])
        try await Lockfile.withLocks(preceding, clock: HeldClock.stopped) {}
    }

    @Test(arguments: [(9.5, false), (10.0, false), (10.5, true)]) func anAbandonedLockIsTakenOnceOlderThanItsStaleAge(age: TimeInterval, acquired: Bool) async throws {
        let path = try abandonedLock()
        let taken = await Result { () async throws(FileError) in
            try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .seconds(10)))], clock: HeldClock.stopped, wallClock: { .testEpoch.addingTimeInterval(age) }) {
                () async throws(FileError) in true
            }
        }
        expectNoDifference(taken[case: \.success], acquired ? true : nil)
        expectNoDifference(taken[case: \.failure]?.errors.map { error in error[case: \.alreadyLocked] }, acquired ? nil : [path])
        #expect(try (path.url.status() == nil) == acquired)
    }

    @Test func contendersHoldTheLockOneAtATimeAndMissNoRelease() async throws {
        let lock = Lockfile(try abandonedLock("count.lock"))
        let contenders = 0..<24
        let count = Mutex(0)
        try await withThrowingTaskGroup { group in
            let waiting = contenders.map { _ in Deferred<Void, Never>() }
            waiting.forEach { arrival in
                group.addTask {
                    let clock = HeldClock { _ in
                        arrival.resolve()
                        try await Task.waitForCancellation()
                    }
                    try await Lockfile.withLocks([lock], within: .seconds(1), clock: clock, wallClock: { .testEpoch }) {
                        let held = count.withLock(\.self)
                        try #require(try lock.path.url.status() != nil)
                        count.withLock { value in value = held + 1 }
                    }
                }
            }
            try await waiting.async.forEach { arrival in try await arrival.value() }
            #expect(count.withLock(\.self) == 0)
            try lock.path.url.remove()
            try await group.waitForAll()
        }
        #expect(count.withLock(\.self) == contenders.count)
        #expect(try lock.path.url.status() == nil)
    }

    @Test func aZeroStaleAgeAdmitsAFreeName() async throws {
        let path = folder.appending("free.lock")
        let held = try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .zero))], clock: HeldClock.stopped) { try path.url.status() != nil }
        #expect(held)
        #expect(try path.url.status() == nil)
    }

    @Test(arguments: [(.seconds(Int64.max), nil), (.seconds(Int64.max) + .nanoseconds(1), .overflow)] as [(Duration, Errno?)]) func aWaitPastTheLastInstantIsRefusedBeforeItsLockIsTaken(
        limit: Duration, refusal: Errno?
    ) async throws {
        let path = folder.appending("long.lock")
        let outcome = await Result { try await Lockfile.withLocks([Lockfile(path)], within: limit, clock: HeldClock.stopped) { true } }
        expectNoDifference(outcome[case: \.success], refusal == nil ? true : nil)
        expectNoDifference((outcome[case: \.failure] as? FileError)?[case: \.system]?.0, refusal)
    }

    @Test func aStaleLockThatCannotBeTakenYetIsAskedForOncePerRenewal() async throws {
        let path = try abandonedLock()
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
        let path = try abandonedLock()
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
        let path = try abandonedLock()
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(path)], within: .seconds(20), clock: HeldClock { _ in throw CancellationError() }, wallClock: { .testEpoch }, {})
        }
        #expect(failure?.isCancellation == true)
    }

    @Test func anAcquisitionCancelledOnItsWayLeavesNoLock() async throws {
        let path = folder.appending("work.lock")
        let claimant = Task {
            let wallClock = { @Sendable in
                Task.cancelCurrent()
                return Date.testEpoch
            }
            _ = try await Lockfile.withLocks([Lockfile(path)], clock: HeldClock.stopped, wallClock: wallClock) { Issue.record("Entered after its cancellation") }
        }
        let failure = await #expect(throws: FileError.self) { try await claimant.value }
        #expect(failure?.isCancellation == true)
        #expect(try path.url.status() == nil)
    }

    @Test func aFailedReleaseStopsAnAcquisitionWithTimeLeft() async throws {
        let (taken, held) = (folder.appending("a.lock"), try abandonedLock("b.lock"))
        let clock = ReadingClock { _ = Result { try taken.removeDirectory() } }
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(held), Lockfile(taken)], within: .seconds(10), clock: clock, wallClock: { .testEpoch }, { Issue.record("Entered beside a held lock") })
        }
        expectNoDifference(failure?.errors.map { error in [error[case: \.alreadyLocked], error[case: \.lockLost]] }, [[held, nil], [nil, taken]])
    }

    // --- [WORK]

    @Test func aFailureOfTheWorkIsThrownAndReleasesTheLock() async throws {
        let lock = folder.appending("work.lock")
        await #expect(throws: Refusal()) { try await Lockfile.withLocks([Lockfile(lock)], clock: HeldClock.stopped) { throw Refusal() } }
        #expect(try lock.url.status() == nil)
    }

    @Test func aFailureOfTheWorkComesBeforeThoseOfItsReleasesInReverseOrder() async throws {
        let (first, second) = (folder.appending("a.lock"), folder.appending("b.lock"))
        let locks = [Lockfile(first), Lockfile(second)]
        @Sendable func removeLocks() throws(FileError) {
            try first.url.remove()
            try second.url.remove()
        }
        let typed = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks(locks, clock: HeldClock.stopped) { () async throws(FileError) in
                try removeLocks()
                throw .invalidPath(first.url)
            }
        }
        let untyped = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks(locks, clock: HeldClock.stopped) {
                try removeLocks()
                throw Refusal()
            }
        }
        expectNoDifference([typed, untyped].map { failure in failure?.errors.map { error in error[case: \.lockLost] } }, Array(repeating: [nil, second, first], count: 2))
        expectNoDifference(typed?.errors.first?.is(\.invalidPath), true)
        expectNoDifference(untyped?.errors.first?.is(\.foundation), true)
    }

    // --- [RENEWAL]

    @Test func aLockAnotherOwnerReplacedEndsTheWorkAndStaysTheirs() async throws {
        let (kept, lost) = (folder.appending("kept.lock"), folder.appending("lost.lock"))
        let replacement = Deferred<Stat.Identity, any Error>()
        let keptWhileWorking = Deferred<Bool, any Error>()
        let failure = await #expect(throws: FileError.self) {
            try await Lockfile.withLocks([Lockfile(kept), Lockfile(lost)], clock: HeldClock()) {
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
        let lock = Lockfile(folder.appending("work.lock"), policy: .init(stale: .seconds(10), update: .seconds(5)))
        let (renewals, pause) = Call<Duration, Void>.held()
        let clock = HeldClock(pause: pause)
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
            holder.cancel()
            _ = await holder.result
        }
        try await started.value()
        holder.cancel()
        let intervals = await Array(
            renewals.prefix(3).map { renewal in
                renewal.answer()
                return renewal.input
            })
        expectNoDifference(intervals, Array(repeating: .seconds(5), count: 3))
        #expect(try lock.path.url.status() != nil)
        finished.resolve()
        try await holder.value
        #expect(try lock.path.url.status() == nil)
    }

    @Test(arguments: [([("a", 2), ("a", 4)], 2), ([("a", 4), ("a", 2)], 4), ([("a", 4), ("b", 2)], 2)] as [([(name: String, update: Int)], Int)])
    func renewalsCountFromTheAcquisitionThenFromTheLastOneAtTheShortestInterval(updates: [(name: String, update: Int)], interval: Int) async throws {
        let locks = updates.map { lock in Lockfile(folder.appending(lock.name), policy: .init(stale: .seconds(10), update: .seconds(lock.update))) }
        let (pauses, pause) = Call<Duration, Void>.held()
        let clock = HeldClock(pause: pause)
        let wallClock = { @Sendable in
            clock.advance(by: .seconds(1))
            return Date.testEpoch
        }
        let recorded = try await Lockfile.withLocks(locks, clock: clock, wallClock: wallClock) {
            await pauses.prefix(6).reduce(into: [Duration]()) { recorded, pause in
                clock.advance(by: recorded.isEmpty ? .milliseconds(9500) : .zero)
                recorded.append(pause.input)
                pause.answer()
            }
        }
        expectNoDifference(recorded, [.seconds(interval - 1)] + Array(repeating: .seconds(interval), count: 5))
    }

    @Test(arguments: [(.success(true), nil), (.success(false), .wouldBlock), (.failure(.ioError), .ioError)] as [(Result<Bool, Errno>, Errno?)])
    func aReleaseWaitsOneRenewalForACompetitorAndTriesOnceMore(leaves: Result<Bool, Errno>, refusal: Errno?) async throws {
        let path = folder.appending("work.lock")
        let (parked, finish) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let (competitor, bound) = (Deferred<Result<FileDescriptor?, Errno>, Never>(), Deferred<Duration, Never>())
        let renewal = Mutex<Deferred<Void, Never>?>(parked)
        let clock = HeldClock { pause in
            switch renewal.withLock({ $0.take() }) {
            case let waiting?:
                waiting.resolve()
                try await Task.waitForCancellation()
            case nil:
                bound.resolve(pause)
                try await competitor.value().get()?.unlock()
            }
        }
        let holder = Task {
            try await Lockfile.withLocks([Lockfile(path, policy: .init(stale: .seconds(10), update: .seconds(2)))], clock: clock) {
                _ = await finish.outcome()
                return true
            }
        }
        defer {
            finish.resolve()
            holder.cancel()
            _ = await holder.result
        }
        try await parked.value()
        let owner = OwnedFileDescriptor(try FileDescriptor.open(path, .readOnly, options: [.directory, .closeOnExec]))
        defer { extendLifetime(owner) }
        try #require(try owner.descriptor.tryLock(.exclusive))
        competitor.resolve(leaves.map { $0 ? owner.descriptor : nil })
        finish.resolve()
        let failure = await holder.result[case: \.failure] as? FileError
        expectNoDifference(failure?[case: \.system]?.0, refusal)
        expectNoDifference(failure?[case: \.system]?.at, refusal.map { _ in path })
        #expect(try (path.url.status() == nil) == (refusal == nil))
        #expect(await bound.wait().get() == .seconds(2))
    }
}
