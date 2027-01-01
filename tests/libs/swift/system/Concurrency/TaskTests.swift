internal import Concurrency
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func endless(_ value: Int, started: Deferred<Void, Never>? = nil, ended: Deferred<Int, Never>) -> @Sendable () async throws(Refusal) -> Int {
    { () async throws(Refusal) in
        started?.resolve()
        _ = await Result(catching: Task.waitForCancellation)
        ended.resolve(value)
        return value
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct TaskTests {

    // --- [RACES]

    @Test func takesTheWorkAndCancelsTheRival() async throws {
        let ended = Deferred<Int, Never>()
        let won = try await Task.race({ () async throws(Refusal) in 1 }, against: { [rival = endless(2, ended: ended)] in await Result(catching: rival) })
        #expect(won == 1)
        #expect(ended.isResolved)
    }

    @Test func takesTheRivalAndCancelsTheWork() async {
        let ended = Deferred<Int, Never>()
        await #expect(throws: Refusal("rival")) { try await Task.race(endless(1, ended: ended), against: { .failure(Refusal("rival")) }) }
        #expect(ended.isResolved)
    }

    @Test func aRivalWithoutAnAnswerLeavesTheWorkToFinish() async {
        let conceded = Deferred<Void, Never>()
        let won = await Task.race {
            _ = await conceded.outcome()
            return 1
        } against: { () async -> Result<Int, Never>? in
            conceded.resolve()
            return nil
        }
        #expect(won == 1)
    }

    // --- [DEADLINES]

    @Test func expiresAtTheDeadlineAndJoinsTheCancelledWork() async {
        let scheduled = Deferred<Duration, Never>()
        let expire = Deferred<Void, Never>()
        let clock = HeldClock { remaining in
            scheduled.resolve(remaining)
            try await expire.value()
        }
        let limit = Duration.seconds(5)
        let deadline = clock.now.advanced(by: limit)
        let started = Deferred<Void, Never>()
        let cleaning = Deferred<Bool, Never>()
        let release = Deferred<Void, Never>()
        let returned = Deferred<Int?, Never>()
        async let bounded: Bool = returned.resolve(
            await Task.withDeadline(in: limit, clock: clock) {
                started.resolve()
                _ = await Result(catching: Task.waitForCancellation)
                cleaning.resolve(Task.isCancelled)
                _ = await release.wait()
                return 1
            })
        _ = await started.outcome()
        #expect(await scheduled.outcome() == .success(limit))
        clock.advance(by: .seconds(4))
        #expect(!cleaning.isResolved)
        expire.resolve()
        #expect(await cleaning.outcome() == .success(true))
        #expect(!returned.isResolved)
        release.resolve()
        let published = await bounded
        #expect(published)
        #expect(clock.now == deadline)
        #expect(returned.result == .success(nil))
    }

    @Test(arguments: [2, 3, 4], [false, true]) func comparesBothDeadlinesBeforeReturningAnOptionalOrThrowing(ticks: Int, fails: Bool) async {
        let failure = Refusal("work")
        let result: Result<Int?, Refusal> = fails ? .failure(failure) : .success(nil)
        let expected = result.map(Optional.some)
        func outcome(in limit: Duration?) async -> Result<Int??, Refusal> {
            let clock = HeldClock.stopped
            let original = clock.now.advanced(by: .seconds(10))
            clock.advance(by: .seconds(7))
            let work = { @Sendable () async throws(Refusal) -> Int? in
                clock.advance(by: .seconds(ticks))
                return try result.get()
            }
            return await Result { () async throws(Refusal) in
                switch limit {
                case let limit?: try await Task.withDeadline(in: limit, clock: clock, work)
                case nil: try await Task.withDeadline(at: original, clock: clock, work)
                }
            }
        }
        let absolute = await outcome(in: nil)
        let remaining = await outcome(in: .seconds(3))
        let fresh = await outcome(in: .seconds(10))
        #expect(absolute == (ticks == 2 ? expected : .success(nil)))
        #expect(remaining == (ticks == 2 ? expected : .success(nil)))
        #expect(fresh == expected)
    }

    @Test func startsNoWorkWhoseTimePassedWhileItWasScheduled() async {
        let tick = Duration.seconds(1)
        let origin = ContinuousClock().systemEpoch
        let clock = HeldClock(now: origin, readStep: tick)
        let deadline = origin.advanced(by: tick)
        let value: Void? = await confirmation(expectedCount: 0) { started in await Task.withDeadline(at: deadline, clock: clock) { started() } }
        #expect(value == nil)
    }

    @Test func aFailedSleepWithdrawsFromTheRace() async {
        let entered = Deferred<Void, Never>()
        let clock = HeldClock { _ in
            entered.resolve()
            throw Refusal("timer")
        }
        let value = await Task.withDeadline(in: .seconds(1), clock: clock) {
            _ = await entered.outcome()
            return 7
        }
        #expect(value == 7)
    }

    @Test func joiningACancelledTimerDoesNotChangeATimelyResult() async {
        let scheduled = Deferred<Void, Never>()
        let cleaning = Deferred<Bool, Never>()
        let release = Deferred<Void, Never>()
        let returned = Deferred<Int?, Never>()
        let clock = HeldClock { _ in
            scheduled.resolve()
            _ = await Result(catching: Task.waitForCancellation)
            cleaning.resolve(Task.isCancelled)
            _ = await release.wait()
        }
        async let operation: Bool = returned.resolve(
            await Task.withDeadline(in: .seconds(10), clock: clock) {
                _ = await scheduled.outcome()
                return 7
            })
        #expect(await cleaning.outcome() == .success(true))
        clock.advance(by: .seconds(11))
        #expect(!returned.isResolved)
        release.resolve()
        let published = await operation
        #expect(published)
        #expect(returned.result == .success(7))
    }

    @Test(arguments: [Duration.zero, .seconds(-1)]) func startsNoWorkWithoutTimeForIt(remaining: Duration) async {
        let clock = HeldClock.stopped
        let instant = clock.now.advanced(by: remaining)
        await confirmation(expectedCount: 0) { started in
            let absolute: Void? = await Task.withDeadline(at: instant, clock: clock) { started() }
            let relative: Void? = await Task.withDeadline(in: remaining, clock: clock) { started() }
            #expect(absolute == nil)
            #expect(relative == nil)
        }
    }

    // --- [CANCELLATION]

    @Test(arguments: [true, false]) func waitingForCancellationThrowsBeforeEntryOrWhileParked(parked: Bool) async {
        let executor = ManualExecutor()
        defer { executor.release() }
        let waiter = Task(executorPreference: executor) { await Result(catching: Task.waitForCancellation) }
        executor.runUntilIdle(limit: parked ? .max : 0)
        waiter.cancel()
        executor.runUntilIdle()
        await #expect(throws: CancellationError.self) { try await waiter.value.get() }
    }
}
