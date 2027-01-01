internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DeferredTests {
    @Test func pollingDistinguishesAPendingAnswerFromACompletedNilAndAFailure() {
        let answer = Deferred<Int?, Refusal>()
        let refused = Deferred<Int?, Refusal>()
        let failure = Refusal("work")
        #expect(answer.result == nil)
        #expect(answer.resolve(nil))
        #expect(answer.result == .success(nil))
        #expect(!answer.resolve(with: .failure(failure)))
        #expect(answer.result == .success(nil))
        #expect(refused.resolve(with: .failure(failure)))
        #expect(refused.result == .failure(failure))
    }

    @Test func theFirstOutcomeReachesEveryWaiterEarlyOrLate() async {
        let deferred = Deferred<Int, Refusal>()
        let executor = ManualExecutor()
        let early = (0..<4).map { _ in Task(executorPreference: executor) { await deferred.outcome() } }
        executor.runUntilIdle()
        #expect(executor.pending == 0)
        let accepted = [deferred.resolve(7), deferred.resolve(with: .failure(Refusal("second")))]
        #expect(executor.pending == early.count)
        executor.release()
        let outcomes = await Array(early.async.map { await $0.value })
        expectNoDifference(accepted, [true, false])
        expectNoDifference(outcomes, Array(repeating: .success(7), count: early.count))
        #expect(await deferred.outcome() == .success(7))
    }

    @Test func cancellingOneWaiterLeavesTheOthersWaiting() async throws {
        let deferred = Deferred<Int, Refusal>()
        let cancelled = Task.immediate { await Result(catching: deferred.value) }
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
        let outcome = await Task {
            Task.cancelCurrent()
            return await deferred.outcome()
        }.value
        expectNoDifference(outcome, nil)
    }

    @Test func aWaiterCancelledBeforeItReadsItsAnswerGetsNoValue() async {
        let deferred = Deferred<Int, Never>()
        let executor = ManualExecutor()
        defer { executor.release() }
        let waiter = Task(executorPreference: executor) { (await deferred.outcome(), await deferred.wait()) }
        executor.runUntilIdle()
        deferred.resolve(7)
        waiter.cancel()
        executor.runUntilIdle()
        let (answer, joined) = await waiter.value
        #expect(answer == nil)
        #expect(joined == .success(7))
    }

    @Test func cancellationDoesNotWithdrawAnUnconditionalWaiter() async {
        let deferred = Deferred<Int, Never>()
        let executor = ManualExecutor()
        defer { executor.release() }
        let waiter = Task(executorPreference: executor) { await deferred.wait() }
        executor.runUntilIdle()
        waiter.cancel()
        executor.runUntilIdle()
        #expect(!deferred.isResolved)
        deferred.resolve(7)
        executor.runUntilIdle()
        #expect(await waiter.value == .success(7))
    }

    @Test func everyThreadReceivesTheSameAnswer() async {
        let deferred = Deferred<Int, Never>()
        let (arrivals, arrival) = AsyncStream<Void>.makeStream()
        let (values, value) = AsyncStream<Int>.makeStream()
        let readers = 0..<4
        readers.forEach { _ in
            Thread.detachNewThread {
                arrival.yield()
                value.yield(deferred.wait().get())
            }
        }
        _ = await Array(arrivals.prefix(readers.count))
        deferred.resolve(7)
        let answers = await Array(values.prefix(readers.count))
        expectNoDifference(answers, Array(repeating: 7, count: readers.count))
    }
}
