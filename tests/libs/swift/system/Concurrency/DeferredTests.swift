internal import Dispatch
internal import TestSupport
internal import Testing

@testable internal import Concurrency

// --- [FIXTURES] ------------------------------------------------------------------------

struct Refusal: CancellableError, Equatable {
    static let cancelled = Self(field: "cancelled")

    let field: String
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DeferredTests {
    @Test func deliversTheFirstOutcomeToEarlyAndLateWaiters() async throws {
        let deferred = Deferred<Int, Refusal>()
        let early = (0..<2).map { _ in Task.immediate { await deferred.outcome() } }
        #expect(deferred.resolve(7))
        #expect(!deferred.resolve(with: .failure(Refusal(field: "second"))))
        #expect(await early[0].value == .success(7))
        #expect(await early[1].value == .success(7))
        #expect(await deferred.outcome() == .success(7))
    }

    @Test func cancellingOneWaiterLeavesTheOthersWaiting() async throws {
        let deferred = Deferred<Int, Refusal>()
        let cancelled = Task.immediate { await Result { () async throws(Refusal) in try await deferred.value() } }
        let waiting = Task.immediate { await deferred.outcome() }
        cancelled.cancel()
        #expect(await cancelled.value == .failure(.cancelled))
        #expect(!deferred.isResolved)
        deferred.resolve(7)
        #expect(await waiting.value == .success(7))
    }

    @Test(arguments: [[], [7]]) func aTaskCancelledBeforeItWaitsGetsNoValue(resolved: [Int]) async {
        let deferred = Deferred<Int, Never>()
        resolved.forEach { value in deferred.resolve(value) }
        let outcome = await withTaskGroup(of: Result<Int, Never>?.self) { group in
            group.cancelAll()
            group.addTask { await deferred.outcome() }
            return await group.next(isolation: #isolation).flatMap(\.self)
        }
        #expect(outcome == nil)
    }

    @Test func aWaiterCancelledBeforeItReadsItsAnswerGetsNoValue() async {
        let deferred = Deferred<Int, Never>()
        let executor = ManualExecutor()
        let waiter = Task(executorPreference: executor) { await deferred.outcome() }
        executor.runUntilIdle()
        deferred.resolve(7)
        waiter.cancel()
        executor.runUntilIdle()
        #expect(await waiter.value == nil)
    }

    @Test func wakesEveryBlockedThread() async {
        let deferred = Deferred<Int, Never>()
        let (starting, start) = AsyncStream<Void>.makeStream()
        let (waking, woke) = AsyncStream<Result<Int, Never>>.makeStream()
        (0..<4).forEach { _ in
            DispatchQueue.global().async {
                start.yield()
                woke.yield(deferred.wait())
            }
        }
        await starting.prefix(4).forEach { _ in }
        deferred.resolve(7)
        let values = await waking.prefix(4).reduce(into: [Int]()) { values, outcome in values.append(outcome.get()) }
        #expect(values == [7, 7, 7, 7])
    }
}
