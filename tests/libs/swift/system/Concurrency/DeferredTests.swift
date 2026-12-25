internal import CustomDump
internal import Foundation
internal import Synchronization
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
    @Test func theFirstOutcomeReachesEveryWaiterEarlyOrLate() async {
        let deferred = Deferred<Int, Refusal>()
        let early = (0..<2).map { _ in Task.immediate { await deferred.outcome() } }
        let accepted = [deferred.resolve(7), deferred.resolve(with: .failure(Refusal(field: "second")))]
        let outcomes = [await early[0].value, await early[1].value, await deferred.outcome()]
        expectNoDifference(accepted, [true, false])
        expectNoDifference(outcomes, [.success(7), .success(7), .success(7)])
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
        expectNoDifference(outcome, nil)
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
        let (waking, woke) = AsyncStream<Int>.makeStream()
        (0..<4).forEach { _ in Thread.detachNewThread { woke.yield(deferred.wait().get()) } }
        _ = await AsyncStream { await Task.yield() }.first { _ in deferred.state.withLock { held in held.waiters.count } == 4 }
        deferred.resolve(7)
        let values = await waking.prefix(4).reduce(into: [Int]()) { values, value in values.append(value) }
        expectNoDifference(values, [7, 7, 7, 7])
    }
}
