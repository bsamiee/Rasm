internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct TurnQueueTests {
    @Test func serializesOperationsSharingAKeyInFIFOOrderWhileDistinctKeysRunConcurrently() async throws {
        let queue = TurnQueue<String>()
        let releaseFirst = Deferred<Void>()
        let log = Mutex<[String]>([])

        let first = Task.immediate {
            try await queue.perform(for: "alpha") { () async throws(CancellationError) in
                log.withLock { entries in entries.append("alpha-1-start") }
                try await releaseFirst.wait()
                log.withLock { entries in entries.append("alpha-1-end") }
            }
        }
        let second = Task.immediate { try await queue.perform(for: "alpha") { log.withLock { entries in entries.append("alpha-2") } } }
        let third = Task.immediate { try await queue.perform(for: "alpha") { log.withLock { entries in entries.append("alpha-3") } } }

        try await queue.perform(for: "beta") { log.withLock { entries in entries.append("beta") } }
        releaseFirst.resolve(())
        try await first.value
        try await second.value
        try await third.value

        expectNoDifference(log.withLock { $0 }, ["alpha-1-start", "beta", "alpha-1-end", "alpha-2", "alpha-3"])
    }

    @Test func skipsCancelledHeadAndInteriorWaitersWithoutLosingTheNextTurn() async throws {
        let queue = TurnQueue<Int>()
        let releaseHolder = Deferred<Void>()
        let log = Mutex<[Int]>([])
        let holder = Task.immediate { try await queue.perform(for: 1) { () async throws(CancellationError) in try await releaseHolder.wait() } }
        let waiting = (0..<5).map { value in
            Task.immediate { try await queue.perform(for: 1, cancelled: Refusal(field: "cancelled")) { () async throws(Refusal) in log.withLock { entries in entries.append(value) } } }
        }
        let cancelled = [0, 2, 4].map { index in waiting[index] }
        cancelled.forEach { task in task.cancel() }
        await withDiscardingTaskGroup { group in cancelled.forEach { task in group.addTask { await #expect(throws: Refusal(field: "cancelled")) { try await task.value } } } }
        releaseHolder.resolve(())
        try await holder.value
        try await waiting[1].value
        try await waiting[3].value
        try await queue.wait(for: 1)
        expectNoDifference(log.withLock { $0 }, [1, 3])
    }

    @Test func shieldsTheTypedOperationAfterAcquiringItsTurn() async throws {
        let queue = TurnQueue<Int>()
        let release = Deferred<Void>()
        let operation = Task.immediate {
            let observed = try await queue.perform(for: 1, cancelled: CancellationError(), cancellation: .shield) { () async throws(CancellationError) -> Bool in
                try await release.wait()
                return Task.isCancelled
            }
            return (observed, Task.isCancelled)
        }
        operation.cancel()
        release.resolve(())
        let (inside, outside) = try await operation.value
        #expect(!inside)
        #expect(outside)
        try await queue.wait(for: 1)
    }
}
