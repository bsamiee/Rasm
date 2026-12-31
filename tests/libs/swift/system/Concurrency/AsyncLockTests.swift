internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Permit: ~Copyable, Sendable {
    let release: @Sendable () -> Void

    deinit { release() }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AsyncLockTests {
    @Test func admitsWaitersOfOneKeyInOrderWhileAnotherKeyRuns() async throws {
        let lock = AsyncLock(keyedBy: String.self)
        let held = Deferred<Void, Never>()
        let log = Recorded<String>()
        let holder = Task.immediate {
            try await lock.withLock(for: "alpha") { () async throws(CancellationError) in
                log.append("alpha 1 starts")
                try await held.value()
                log.append("alpha 1 ends")
            }
        }
        let queued = [2, 3].map { turn in Task.immediate { try await lock.withLock(for: "alpha") { () async throws(CancellationError) in log.append("alpha \(turn)") } }
        }
        try await lock.withLock(for: "beta") { () async throws(CancellationError) in log.append("beta") }
        held.resolve()
        try await holder.value
        try await queued[0].value
        try await queued[1].value
        expectNoDifference(log.elements, ["alpha 1 starts", "beta", "alpha 1 ends", "alpha 2", "alpha 3"])
    }

    @Test func aTurnCancelledInTheQueueOrOnItsWayInIsPassedOn() async throws {
        let lock = AsyncLock()
        let held = Deferred<Void, Never>()
        let entries = Recorded<Int>()
        let executor = ManualExecutor()
        defer { executor.release() }
        let holder = Task.immediate { try await lock.withLock { _ = await held.outcome() } }
        let waiting = (0..<4).map { turn in
            Task(executorPreference: executor) { await Result { try await lock.withLock { entries.append(turn) } } }
        }
        executor.runUntilIdle()
        waiting[0].cancel()
        executor.runUntilIdle()
        expectNoDifference(entries.elements, [])
        held.resolve()
        try await holder.value
        waiting[1].cancel()
        executor.runUntilIdle()
        let outcomes = await Array(waiting.async.map { await $0.value })
        expectNoDifference(entries.elements, [2, 3])
        outcomes.prefix(2).forEach { outcome in #expect(throws: CancellationError.self) { try outcome.get() } }
        try outcomes.suffix(2).forEach { outcome in try outcome.get() }
    }

    @Test func aFailingBodyPassesTheLockOn() async throws {
        let lock = AsyncLock()
        await #expect(throws: Refusal("body")) { try await lock.withLock { () async throws(Refusal) in throw Refusal("body") } }
        let next = try await lock.withLock { () async throws(Refusal) in 1 }
        #expect(next == 1)
    }

    @Test @MainActor func returnsOneOwnedValueFromEveryBodyOnTheCallingActor() async throws {
        let count = Atomic(0)
        let lock = AsyncLock()
        let keyed = AsyncLock(keyedBy: String.self)
        func make() async -> Permit {
            await Task.yield()
            MainActor.assertIsolated()
            return Permit { count.add(1, ordering: .relaxed) }
        }
        _ = try await lock.withLock { await make() }
        #expect(count.load(ordering: .relaxed) == 1)
        _ = try await keyed.withLock(for: "alpha") { await make() }
        #expect(count.load(ordering: .relaxed) == 2)
        _ = try await lock.withLock { () async throws(Refusal) in await make() }
        #expect(count.load(ordering: .relaxed) == 3)
        _ = try await keyed.withLock(for: "alpha") { () async throws(Refusal) in await make() }
        #expect(count.load(ordering: .relaxed) == 4)
    }

    @Test func admitsAsManyHoldersAsItsWidth() async throws {
        let lock = AsyncLock(width: 2)
        let releases = (0..<3).map { _ in Deferred<Void, Never>() }
        let entered = Recorded<Int>()
        let holders = releases.indices.map { turn in
            Task.immediate {
                try await lock.withLock { () async throws(CancellationError) in
                    entered.append(turn)
                    try await releases[turn].value()
                }
            }
        }
        expectNoDifference(entered.elements, [0, 1])
        releases[1].resolve()
        try await holders[1].value
        [0, 2].forEach { turn in releases[turn].resolve() }
        try await holders[0].value
        try await holders[2].value
        expectNoDifference(entered.elements, [0, 1, 2])
    }

    @Test func aLockTakenOnlyIfAvailableSkipsAHeldKeyAndFreesItsOwn() async throws {
        let lock = AsyncLock(keyedBy: String.self)
        let (held, other) = try await lock.withLock(for: "alpha") { (lock.withLockIfAvailable(for: "alpha") { 1 }, lock.withLockIfAvailable(for: "beta") { 2 }) }
        expectNoDifference([held, other], [nil, 2])
        #expect(throws: Refusal()) { try lock.withLockIfAvailable(for: "alpha") { () throws(Refusal) in throw Refusal() } }
        expectNoDifference(lock.withLockIfAvailable(for: "alpha") { 3 }, 3)
    }
}
