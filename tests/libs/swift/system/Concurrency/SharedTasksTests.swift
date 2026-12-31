internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Concurrency

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SharedTasksTests {
    private let tasks = SharedTasks<String, Int, Refusal>()
    private let gate = Deferred<Int, Refusal>()

    @Test func aCreatorCanAskForAnotherKeyBeforeReturning() async {
        let result = await Task(executorPreference: InlineExecutor()) { await tasks.outcome(for: "image") { [tasks] () async throws(Refusal) in try await tasks.value(for: "icon") { 7 } } }.value
        #expect(result == .success(7))
    }

    @Test func aCancelledCreatorLeavesItsKeyUnclaimed() async {
        let executor = ManualExecutor()
        let starts = Recorded<Int>()
        let creator = Task(executorPreference: executor) {
            await tasks.outcome(for: "image") {
                starts.append(1)
                return 1
            }
        }
        creator.cancel()
        executor.release()
        #expect(await creator.value == nil)
        #expect(await tasks.outcome(for: "image") { 2 } == .success(2))
        #expect(starts.elements.isEmpty)
    }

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
        let running = Deferred<Void, Never>()
        let image = Task.immediate {
            await tasks.outcome(for: "image") { [gate] () async throws(Refusal) in
                running.resolve()
                return try await gate.value()
            }
        }
        _ = await running.outcome()
        let icon = await tasks.outcome(for: "icon") { 1 }
        gate.resolve(7)
        let outcomes = [icon, await image.value]
        expectNoDifference(outcomes, [.success(1), .success(7)])
    }

    @Test func aFailureReachesEveryCallerAndIsNotKept() async throws {
        let waiting = (0..<2).map { _ in Task.immediate { await tasks.outcome(for: "image") { [gate] () async throws(Refusal) in try await gate.value() } } }
        gate.resolve(with: .failure(Refusal("work")))
        #expect(await waiting[0].value == .failure(Refusal("work")))
        #expect(await waiting[1].value == .failure(Refusal("work")))
        #expect(try await tasks.value(for: "image") { 1 } == 1)
    }

    @Test func aCancelledCallerLeavesAtOnceAndTheLastToLeaveCancelsTheWork() async throws {
        let running = Deferred<Void, Never>()
        let ended = Deferred<Bool, Never>()
        let work = { @Sendable [gate] () async throws(Refusal) in
            running.resolve()
            _ = await gate.outcome()
            ended.resolve(Task.isCancelled)
            return 1
        }
        let waiting = (0..<2).map { _ in Task.immediate { await Result { () async throws(Refusal) in try await tasks.value(for: "image", work) } } }
        _ = await running.outcome()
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
        let running = Deferred<TaskPriority, Never>()
        let work = { @Sendable [gate] () async throws(Refusal) in
            running.resolve(Task.currentPriority)
            _ = try await gate.value()
            return Int(Task.currentPriority.rawValue)
        }
        let patient = Task.detached(priority: .background) { [tasks] in await tasks.outcome(for: "image", work) }
        let initial = await running.wait().get()
        #expect(initial < .high)
        let urgent = Task.immediate(priority: .high) { await tasks.outcome(for: "image", work) }
        gate.resolve(7)
        #expect(await patient.value == .success(Int(TaskPriority.high.rawValue)))
        #expect(await urgent.value == .success(Int(TaskPriority.high.rawValue)))
    }

    @Test func raisingAnExistingCallerPromotesTheProducerOutsideTheQueueLock() async {
        let installed = Deferred<TaskPriority, Never>()
        let raised = Deferred<TaskPriority, Never>()
        let failure = Refusal("work")
        let patient = Task.detached(priority: .background) { [tasks, gate] in
            await tasks.outcome(for: "image") { () async throws(Refusal) in
                let outcome = await withTaskPriorityEscalationHandler {
                    installed.resolve(Task.currentPriority)
                    return await gate.wait()
                } onPriorityEscalated: { _, priority in
                    raised.resolve(priority)
                }
                return try outcome.get()
            }
        }
        let initial = await installed.wait().get()
        #expect(initial < .high)
        patient.escalatePriority(to: .high)
        let priority = await raised.outcome()
        #expect((priority?.get() ?? .background) >= .high)
        let neighbor = Task.immediate { await tasks.outcome(for: "image") { 0 } }
        gate.resolve(with: .failure(failure))
        #expect(await patient.value == .failure(failure))
        #expect(await neighbor.value == .failure(failure))
    }

    @Test func anAbandonedRunEndsWithoutTheRunThatFollowedIt() async {
        let running = Deferred<Void, Never>()
        let ended = Deferred<Void, Never>()
        let abandoned = Task.immediate {
            await tasks.outcome(for: "image") { [gate, release = Snapshot(value: 0) { ended.resolve() }] () async throws(Refusal) in
                defer { extendLifetime(release) }
                running.resolve()
                return await gate.wait() == .success(7) ? 2 : 1
            }
        }
        _ = await running.outcome()
        abandoned.cancel()
        #expect(await abandoned.value == nil)
        let next = Deferred<Int, Refusal>()
        let started = Deferred<Void, Never>()
        let second = Task.immediate {
            await tasks.outcome(for: "image") { () async throws(Refusal) in
                started.resolve()
                return try await next.value()
            }
        }
        _ = await started.outcome()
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
        defer { executor.release() }
        let slow = Task(executorPreference: executor) { await tasks.outcome(for: "image", work) }
        executor.runUntilIdle()
        let asking = Task(executorPreference: InlineExecutor()) {
            let answers = [await tasks.outcome(for: "image", work), await tasks.outcome(for: "image", work)]
            restarted.resolve()
            return answers
        }
        gates[0].resolve(1)
        _ = await restarted.outcome()
        executor.runUntilIdle()
        #expect(await slow.value == .success(1))
        gates[1].resolve(2)
        #expect(await asking.value == [.success(1), .success(2)])
    }
}
