internal import Concurrency
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SharedTasksTests {
    private let tasks = SharedTasks<String, Int, Refusal>()
    private let gate = Deferred<Int, Refusal>()

    @Test func callersOfOneKeyShareOneRunAndTheNextStartsAgain() async throws {
        let starts = Atomic(0)
        let work = { @Sendable [gate] () async throws(Refusal) in
            starts.add(1, ordering: .relaxed)
            return try await gate.value()
        }
        let waiting = (0..<3).map { _ in Task.immediate { await tasks.outcome(for: "image", work) } }
        let other = try await tasks.value(for: "icon") { 1 }
        gate.resolve(7)
        #expect(await waiting[0].value == .success(7))
        #expect(await waiting[1].value == .success(7))
        #expect(await waiting[2].value == .success(7))
        #expect(other == 1)
        #expect(starts.load(ordering: .relaxed) == 1)
        #expect(try await tasks.value(for: "image", work) == 7)
        #expect(starts.load(ordering: .relaxed) == 2)
    }

    @Test func aFailureReachesEveryCallerAndIsNotKept() async throws {
        let waiting = (0..<2).map { _ in Task.immediate { await tasks.outcome(for: "image") { [gate] () async throws(Refusal) in try await gate.value() } } }
        gate.resolve(with: .failure(Refusal(field: "work")))
        #expect(await waiting[0].value == .failure(Refusal(field: "work")))
        #expect(await waiting[1].value == .failure(Refusal(field: "work")))
        #expect(try await tasks.value(for: "image") { 1 } == 1)
    }

    @Test func aCancelledCallerLeavesAtOnceAndTheLastToLeaveCancelsTheWork() async throws {
        let ended = Deferred<Bool, Never>()
        let work = { @Sendable [gate] () async throws(Refusal) in
            _ = await gate.outcome()
            ended.resolve(Task.isCancelled)
            return 1
        }
        let waiting = (0..<2).map { _ in Task.immediate { await Result { () async throws(Refusal) in try await tasks.value(for: "image", work) } } }
        waiting[0].cancel()
        #expect(await waiting[0].value == .failure(.cancelled))
        #expect(!ended.isResolved)
        waiting[1].cancel()
        #expect(await waiting[1].value == .failure(.cancelled))
        #expect(await ended.outcome() == .success(true))
    }

    @Test func aCallerAfterAnAbandonedRunStartsItsOwn() async throws {
        let abandoned = Task.immediate { await tasks.outcome(for: "image") { [gate] () async throws(Refusal) in await withTaskCancellationShield { await gate.outcome() == nil ? 1 : 2 } } }
        abandoned.cancel()
        #expect(await abandoned.value == nil)
        #expect(try await tasks.value(for: "image") { 3 } == 3)
        gate.resolve(7)
    }

    @Test func aCallerAskingAgainDoesNotGetTheRunItJustRead() async throws {
        let starts = Atomic(0)
        let work = { @Sendable [gate] () async throws(Refusal) in
            _ = try await gate.value()
            return starts.add(1, ordering: .relaxed).newValue
        }
        let executor = ManualExecutor()
        let slow = Task(executorPreference: executor) { await tasks.outcome(for: "image", work) }
        executor.runUntilIdle()
        let first = Task.immediate { await tasks.outcome(for: "image", work) }
        gate.resolve(7)
        #expect(await first.value == .success(1))
        #expect(try await tasks.value(for: "image", work) == 2)
        executor.release()
        #expect(await slow.value == .success(1))
    }
}
