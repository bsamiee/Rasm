import Concurrency
import CustomDump
import Synchronization
import TestSupport
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
struct TurnQueueTests {
    @Test
    func serializesOperationsSharingAKeyInFIFOOrderWhileDistinctKeysRunConcurrently() async throws {
        let queue = TurnQueue<String>()
        let (firstStarted, markFirstStarted) = AsyncStream<Void>.makeStream()
        let releaseFirst = Deferred<Void>()
        let log = Mutex<[String]>([])

        let first = Task {
            try await queue.perform(for: "alpha") {
                log.withLock { entries in entries.append("alpha-1-start") }
                markFirstStarted.yield()
                markFirstStarted.finish()
                try await releaseFirst.wait()
                log.withLock { entries in entries.append("alpha-1-end") }
            }
        }
        _ = await firstStarted.first { _ in true }

        let (secondQueued, markSecondQueued) = AsyncStream<Void>.makeStream()
        let second = Task {
            markSecondQueued.yield()
            markSecondQueued.finish()
            try await queue.perform(for: "alpha") {
                log.withLock { entries in entries.append("alpha-2") }
            }
        }
        _ = await secondQueued.first { _ in true }

        try await queue.perform(for: "beta") {
            log.withLock { entries in entries.append("beta") }
        }
        releaseFirst.resolve(())
        try await first.value
        try await second.value

        let recorded = log.withLock { entries in entries }
        expectNoDifference(recorded, ["alpha-1-start", "beta", "alpha-1-end", "alpha-2"])
    }

    @Test
    func cancelsAWaitingTurnWithoutDisturbingTheActiveHolderOrSubsequentWaiters() async throws {
        let queue = TurnQueue<Int>()
        let (holderEntered, markHolderEntered) = AsyncStream<Void>.makeStream()
        let releaseHolder = Deferred<Void>()

        let holder = Task {
            try await queue.perform(for: 1) {
                markHolderEntered.yield()
                markHolderEntered.finish()
                try await releaseHolder.wait()
            }
        }
        _ = await holderEntered.first { _ in true }

        let cancelledTask = Task {
            try await queue.perform(for: 1, cancelled: Refusal(field: "cancelled")) { () async throws(Refusal) -> Int in 99 }
        }
        await Task.yield()
        cancelledTask.cancel()
        await #expect(throws: Refusal(field: "cancelled")) { try await cancelledTask.value }

        let follower = Task {
            try await queue.perform(for: 1, cancelled: Refusal(field: "cancelled")) { () async throws(Refusal) -> Int in 42 }
        }
        releaseHolder.resolve(())
        try await holder.value
        let followerValue = try await follower.value
        expectNoDifference(followerValue, 42)
    }
}
