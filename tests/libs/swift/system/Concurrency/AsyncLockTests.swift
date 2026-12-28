internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AsyncLockTests {
    @Test func admitsWaitersOfOneKeyInOrderWhileAnotherKeyRuns() async throws {
        let lock = AsyncLock(keyedBy: String.self)
        let held = Deferred<Void, Never>()
        let log = Mutex<[String]>([])
        let holder = Task.immediate {
            try await lock.withLock(for: "alpha") { () async throws(CancellationError) in
                log.withLock { entries in entries.append("alpha 1 starts") }
                try await held.value()
                log.withLock { entries in entries.append("alpha 1 ends") }
            }
        }
        let queued = [2, 3].map { turn in Task.immediate { try await lock.withLock(for: "alpha") { () async throws(CancellationError) in log.withLock { entries in entries.append("alpha \(turn)") } } }
        }
        try await lock.withLock(for: "beta") { () async throws(CancellationError) in log.withLock { entries in entries.append("beta") } }
        held.resolve()
        try await holder.value
        try await queued[0].value
        try await queued[1].value
        expectNoDifference(log.withLock(\.self), ["alpha 1 starts", "beta", "alpha 1 ends", "alpha 2", "alpha 3"])
    }

    @Test func cancelledWaitersGiveUpTheirTurnAndLetNobodyInEarly() async throws {
        let lock = AsyncLock()
        let held = Deferred<Void, Never>()
        let log = Mutex<[Int]>([])
        let executor = ManualExecutor()
        let holder = Task.immediate { try await lock.withLock { () async throws(CancellationError) in try await held.value() } }
        let waiting = (0..<5).map { turn in
            Task(executorPreference: executor) {
                await Result { () async throws(Refusal) in
                    try await lock.withLock { () async throws(Refusal) in log.withLock { entries in entries.append(turn) } }
                    return turn
                }
            }
        }
        executor.runUntilIdle()
        [0, 2, 4].forEach { turn in waiting[turn].cancel() }
        executor.runUntilIdle()
        expectNoDifference(log.withLock(\.self), [])
        held.resolve()
        try await holder.value
        executor.release()
        let outcomes = await Array(waiting.async.map { await $0.value })
        expectNoDifference(log.withLock(\.self), [1, 3])
        expectNoDifference(outcomes, [.failure(.cancelled), .success(1), .failure(.cancelled), .success(3), .failure(.cancelled)])
    }

    @Test func aFailingBodyPassesTheLockOn() async throws {
        let lock = AsyncLock()
        await #expect(throws: Refusal(field: "body")) { try await lock.withLock { () async throws(Refusal) in throw Refusal(field: "body") } }
        let next = try await lock.withLock { () async throws(Refusal) in 1 }
        #expect(next == 1)
    }

    @Test func admitsAsManyHoldersAsItsWidth() async throws {
        let lock = AsyncLock(width: 2)
        let releases = (0..<3).map { _ in Deferred<Void, Never>() }
        let entered = Mutex<[Int]>([])
        let holders = releases.indices.map { turn in
            Task.immediate {
                try await lock.withLock { () async throws(CancellationError) in
                    entered.withLock { turns in turns.append(turn) }
                    try await releases[turn].value()
                }
            }
        }
        expectNoDifference(entered.withLock(\.self), [0, 1])
        releases[1].resolve()
        try await holders[1].value
        [0, 2].forEach { turn in releases[turn].resolve() }
        try await holders[0].value
        try await holders[2].value
        expectNoDifference(entered.withLock(\.self), [0, 1, 2])
    }
}
