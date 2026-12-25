internal import Concurrency
internal import CustomDump
internal import MemberwiseInit
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

@MemberwiseInit(.fileprivate) private final class Release: Sendable {
    @Init(label: "_") fileprivate let notify: @Sendable () -> Void

    deinit { notify() }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SharedTasksTests {
    private let tasks = SharedTasks<String, Int, Refusal>()
    private let gate = Deferred<Int, Refusal>()

    @Test func callersWaitingTogetherShareARunAndALaterOneStartsItsOwn() async {
        let starts = Atomic(0)
        let work = { @Sendable [gate] () async throws(Refusal) in
            let start = starts.add(1, ordering: .relaxed).newValue
            _ = try await gate.value()
            return start
        }
        let together = (0..<3).map { _ in Task.immediate { await tasks.outcome(for: "image", work) } }
        gate.resolve(7)
        let outcomes = [await together[0].value, await together[1].value, await together[2].value, await tasks.outcome(for: "image", work)]
        expectNoDifference(outcomes, [.success(1), .success(1), .success(1), .success(2)])
    }

    @Test func aRunningKeyHoldsUpNoOther() async {
        let image = Task.immediate { await tasks.outcome(for: "image") { [gate] () async throws(Refusal) in try await gate.value() } }
        let icon = await tasks.outcome(for: "icon") { 1 }
        gate.resolve(7)
        let outcomes = [icon, await image.value]
        expectNoDifference(outcomes, [.success(1), .success(7)])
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

    @Test func aCallerCancelledBeforeItAsksStartsNothing() async {
        let starts = Atomic(0)
        let outcome = await withTaskGroup(of: Result<Int, Refusal>?.self) { group in
            group.cancelAll()
            group.addTask { await tasks.outcome(for: "image") { starts.add(1, ordering: .relaxed).newValue } }
            return await group.next(isolation: #isolation).flatMap(\.self)
        }
        #expect(outcome == nil)
        #expect(starts.load(ordering: .relaxed) == 0)
    }

    @Test func aCallerOfHigherPriorityRaisesTheWork() async {
        let work = { @Sendable [gate] () async throws(Refusal) in
            _ = try await gate.value()
            return Int(Task.currentPriority.rawValue)
        }
        let patient = Task.immediate(priority: .background) { await tasks.outcome(for: "image", work) }
        let urgent = Task.immediate(priority: .high) { await tasks.outcome(for: "image", work) }
        gate.resolve(7)
        #expect(await patient.value == .success(Int(TaskPriority.high.rawValue)))
        #expect(await urgent.value == .success(Int(TaskPriority.high.rawValue)))
    }

    @Test func anAbandonedRunEndsWithoutTheRunThatFollowedIt() async {
        let ended = Deferred<Void, Never>()
        let abandoned = { (release: Release) in
            Task.immediate {
                await tasks.outcome(for: "image") { [gate] () async throws(Refusal) in
                    withExtendedLifetime(release) {}
                    return await withTaskCancellationShield { await gate.outcome() == nil ? 1 : 2 }
                }
            }
        }(Release { ended.resolve() })
        abandoned.cancel()
        #expect(await abandoned.value == nil)
        let next = Deferred<Int, Refusal>()
        let second = Task.immediate { await tasks.outcome(for: "image") { () async throws(Refusal) in try await next.value() } }
        gate.resolve(7)
        _ = await ended.outcome()
        let third = Task.immediate { await tasks.outcome(for: "image") { 4 } }
        next.resolve(3)
        #expect(await second.value == .success(3))
        #expect(await third.value == .success(3))
    }

    @Test func aCallerAskingAgainAsItIsAnsweredStartsARunThatASlowOneLeavesAlone() async {
        let starts = Atomic(0)
        let (gates, restarted) = ([gate, Deferred<Int, Refusal>()], Deferred<Void, Never>())
        let work = { @Sendable () async throws(Refusal) in
            let start = starts.add(1, ordering: .relaxed).oldValue
            switch start {
            case 0: ()
            default: restarted.resolve()
            }
            return try await gates[start].value()
        }
        let executor = ManualExecutor()
        let slow = Task(executorPreference: executor) { await tasks.outcome(for: "image", work) }
        executor.runUntilIdle()
        let asking = Task(executorPreference: InlineExecutor()) {
            let answers = [await tasks.outcome(for: "image", work), await tasks.outcome(for: "image", work)]
            restarted.resolve()
            return answers
        }
        gates[0].resolve(1)
        _ = await restarted.outcome()
        executor.release()
        #expect(await slow.value == .success(1))
        gates[1].resolve(2)
        #expect(await asking.value == [.success(1), .success(2)])
    }
}
