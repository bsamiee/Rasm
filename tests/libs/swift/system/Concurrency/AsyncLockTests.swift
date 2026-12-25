internal import Concurrency
internal import Synchronization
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
        #expect(log.withLock(\.self) == ["alpha 1 starts", "beta", "alpha 1 ends", "alpha 2", "alpha 3"])
    }

    @Test func passesOverCancelledWaiters() async throws {
        let lock = AsyncLock()
        let held = Deferred<Void, Never>()
        let log = Mutex<[Int]>([])
        let holder = Task.immediate { try await lock.withLock { () async throws(CancellationError) in try await held.value() } }
        let waiting = (0..<5).map { turn in
            Task.immediate {
                await Result { () async throws(Refusal) in
                    try await lock.withLock { () async throws(Refusal) in
                        log.withLock { entries in entries.append(turn) }
                        return turn
                    }
                }
            }
        }
        let cancelled = [0, 2, 4].map { turn in waiting[turn] }
        cancelled.forEach { task in task.cancel() }
        #expect(await cancelled[0].value == .failure(.cancelled))
        #expect(await cancelled[1].value == .failure(.cancelled))
        #expect(await cancelled[2].value == .failure(.cancelled))
        held.resolve()
        try await holder.value
        #expect(await waiting[1].value == .success(1))
        #expect(await waiting[3].value == .success(3))
        #expect(log.withLock(\.self) == [1, 3])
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
        #expect(entered.withLock(\.self) == [0, 1])
        releases[1].resolve()
        try await holders[1].value
        [0, 2].forEach { turn in releases[turn].resolve() }
        try await holders[2].value
        #expect(entered.withLock(\.self) == [0, 1, 2])
    }
}
