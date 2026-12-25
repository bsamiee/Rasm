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
            try await lock.withLock(for: "alpha", cancelled: CancellationError()) { () async throws(CancellationError) in
                log.withLock { entries in entries.append("alpha 1 starts") }
                try await held.value(cancelled: CancellationError())
                log.withLock { entries in entries.append("alpha 1 ends") }
            }
        }
        let queued = [2, 3].map { turn in
            Task.immediate {
                try await lock.withLock(for: "alpha", cancelled: CancellationError()) { () async throws(CancellationError) in log.withLock { entries in entries.append("alpha \(turn)") } }
            }
        }
        try await lock.withLock(for: "beta", cancelled: CancellationError()) { () async throws(CancellationError) in log.withLock { entries in entries.append("beta") } }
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
        let holder = Task.immediate { try await lock.withLock(cancelled: CancellationError()) { () async throws(CancellationError) in try await held.value(cancelled: CancellationError()) } }
        let waiting = (0..<5).map { turn in
            Task.immediate {
                await Result { () async throws(Refusal) in
                    try await lock.withLock(cancelled: Refusal(field: "cancelled")) { () async throws(Refusal) in
                        log.withLock { entries in entries.append(turn) }
                        return turn
                    }
                }
            }
        }
        let cancelled = [0, 2, 4].map { turn in waiting[turn] }
        cancelled.forEach { task in task.cancel() }
        #expect(await cancelled[0].value == .failure(Refusal(field: "cancelled")))
        #expect(await cancelled[1].value == .failure(Refusal(field: "cancelled")))
        #expect(await cancelled[2].value == .failure(Refusal(field: "cancelled")))
        held.resolve()
        try await holder.value
        #expect(await waiting[1].value == .success(1))
        #expect(await waiting[3].value == .success(3))
        #expect(log.withLock(\.self) == [1, 3])
    }

    @Test func aFailingBodyPassesTheLockOn() async throws {
        let lock = AsyncLock()
        await #expect(throws: Refusal(field: "body")) { try await lock.withLock(cancelled: Refusal(field: "cancelled")) { () async throws(Refusal) in throw Refusal(field: "body") } }
        let next = try await lock.withLock(cancelled: Refusal(field: "cancelled")) { () async throws(Refusal) in 1 }
        #expect(next == 1)
    }
}
