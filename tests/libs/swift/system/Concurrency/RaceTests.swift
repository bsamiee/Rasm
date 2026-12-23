internal import Clocks
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

struct Refusal: Error, Equatable, LocalizedError {
    let field: String

    var errorDescription: String? { "Refused \(field)" }
}

private func pending(_ value: Int, cancelled: AsyncStream<Int>.Continuation) -> @Sendable () async throws(Refusal) -> Int {
    { () async throws(Refusal) -> Int in
        do { try await Task.waitForCancellation() } catch { cancelled.yield(value) }
        return value
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct RaceTests {

    // --- [OUTCOMES]

    @Test func answersWithTheWorkFinishingBeforeTheTimeout() async throws {
        let value = try await Task.withTimeout(.seconds(5), expired: Refusal(field: "timeout"), clock: TestClock<Duration>()) { () async throws(Refusal) -> Int in 1 }
        expectNoDifference(value, 1)
    }

    @Test func expiresAtTheTimeoutAndCancelsTheWork() async {
        let (starts, started) = AsyncStream<Void>.makeStream()
        let clock = ScheduledClock { _ in _ = await starts.first { _ in true } }
        let start = clock.now
        let (interruptions, interrupted) = AsyncStream<Int>.makeStream()
        let ended = await Result { () async throws(Refusal) -> Int in
            try await Task.withTimeout(.seconds(5), expired: Refusal(field: "timeout"), clock: clock) { () async throws(Refusal) -> Int in
                started.yield()
                return try await pending(1, cancelled: interrupted)()
            }
        }
        interrupted.finish()
        let cancelled = await interruptions.reduce(into: [Int]()) { cancelled, value in cancelled.append(value) }
        expectNoDifference(ended, .failure(Refusal(field: "timeout")))
        expectNoDifference(start.duration(to: clock.now), .seconds(5))
        expectNoDifference(cancelled, [1])
    }

    @Test func expiresAndUnregistersACallbackThatNeverAnswers() async {
        let (registration, registered) = AsyncStream<Never>.makeStream()
        let clock = ScheduledClock { _ in
            var signal = registration.makeAsyncIterator()
            _ = await signal.next(isolation: #isolation)
        }
        let start = clock.now
        let stops = Mutex(0)
        let outcome = await Result { () async throws(Refusal) -> Int in
            try await Task.withTimeout(.seconds(5), expired: Refusal(field: "timeout"), cancelled: Refusal(field: "cancelled"), clock: clock) { _ in
                registered.finish()
                return { stops.withLock { count in count += 1 } }
            }
        }
        expectNoDifference(outcome, .failure(Refusal(field: "timeout")))
        expectNoDifference(start.duration(to: clock.now), .seconds(5))
        expectNoDifference(stops.withLock { $0 }, 1)
    }

    @Test(arguments: [Result<Int, Refusal>.success(1), .failure(Refusal(field: "host"))]) func answersWithTheCallbackOutcomeBeforeTheTimeout(answered: Result<Int, Refusal>) async {
        let outcome = await Result { () async throws(Refusal) -> Int in
            try await Task.withTimeout(.seconds(5), expired: Refusal(field: "timeout"), cancelled: Refusal(field: "cancelled"), clock: TestClock<Duration>()) { answer in
                answer(answered)
                answer(.failure(Refusal(field: "duplicate")))
                return nil
            }
        }
        expectNoDifference(outcome, answered)
    }

    @Test func startsNoCallbackOnceTheCallerIsCancelled() async {
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (ready, markReady) = AsyncStream<Void>.makeStream()
        let caller = Task { () async -> Result<Int, Refusal> in
            markReady.yield()
            markReady.finish()
            _ = await Result(catching: Task.waitForCancellation)
            return await Result { () async throws(Refusal) -> Int in
                try await Task.withTimeout(.seconds(5), expired: Refusal(field: "timeout"), cancelled: Refusal(field: "cancelled"), clock: TestClock<Duration>()) { _ in
                    started.yield()
                    return nil
                }
            }
        }
        _ = await ready.first { _ in true }
        caller.cancel()
        let outcome = await caller.value
        started.finish()
        let count = await starts.reduce(0) { count, _ in count + 1 }
        expectNoDifference(outcome, .failure(Refusal(field: "cancelled")))
        expectNoDifference(count, 0)
    }

    @Test(arguments: [(true, 1, 2), (false, 2, 1)]) func takesTheFirstOutcomeAndCancelsTheOther(workFinishesFirst: Bool, winner: Int, loser: Int) async throws {
        let (interruptions, interrupted) = AsyncStream<Int>.makeStream()
        let finished: @Sendable (Int) -> @Sendable () async throws(Refusal) -> Int = { value in { () async throws(Refusal) -> Int in value } }
        let won = try await Task.race(workFinishesFirst ? finished(1) : pending(1, cancelled: interrupted), against: workFinishesFirst ? pending(2, cancelled: interrupted) : finished(2))
        interrupted.finish()
        let cancelled = await interruptions.reduce(into: [Int]()) { cancelled, value in cancelled.append(value) }
        expectNoDifference(won, winner)
        expectNoDifference(cancelled, [loser])
    }

    // --- [SLEEPS]

    @Test(arguments: [Duration.zero, .nanoseconds(-1)]) func reachedDeadlinesDoNotEnterTheWait(offset: Duration) async throws {
        let clock = ScheduledClock { delay in Issue.record("Entered the wait for a reached deadline with remaining duration \(delay)") }
        let now = clock.now
        try await clock.sleep(until: now.advanced(by: offset), tolerance: nil)
        #expect(clock.now == now)
    }

    @Test func acceptsAnExpiredDeadlineBeyondTheRangeOfADuration() async throws {
        let origin = ContinuousClock().systemEpoch
        let now = origin.advanced(by: .nanoseconds(1))
        let expired = origin.advanced(by: Duration(attoseconds: .min))
        let clock = ScheduledClock(now: now) { _ in Issue.record("Entered the wait for an expired deadline") }
        try await clock.sleep(until: expired, tolerance: nil)
        #expect(clock.now == now)
    }

    @Test(arguments: [Duration.zero, .seconds(1)]) func cancelledSleepDoesNotEnterTheWaitOrAdvanceTime(delay: Duration) async {
        let clock = ScheduledClock { delay in Issue.record("Entered the wait after cancellation with remaining duration \(delay)") }
        let start = clock.now
        await withDiscardingTaskGroup { group in
            group.cancelAll()
            group.addTask { await #expect(throws: CancellationError.self) { try await clock.sleep(until: start.advanced(by: delay), tolerance: nil) } }
        }
        #expect(clock.now == start)
    }

    @Test(arguments: [Result<Void, Refusal>.success(()), .failure(Refusal(field: "wait"))]) func cancellationWhileWaitingPreservesManualAdvance(wake: Result<Void, Refusal>) async {
        let (registration, registered) = AsyncStream<Duration>.makeStream()
        let blocked = AsyncStream<Never>.makeStream().stream
        let clock = ScheduledClock { remaining in
            registered.yield(remaining)
            registered.finish()
            var wait = blocked.makeAsyncIterator()
            _ = await wait.next(isolation: #isolation)
            try wake.get()
        }
        let start = clock.now
        let delay = Duration.seconds(1)
        await withDiscardingTaskGroup { group in
            group.addTask { await #expect(throws: CancellationError.self) { try await clock.sleep(for: delay) } }
            let registered = await registration.first { _ in true }
            expectNoDifference(registered, delay)
            clock.advance(by: delay / 2)
            group.cancelAll()
        }
        expectNoDifference(start.duration(to: clock.now), delay / 2)
    }

    @Test func reportsAnUncancelledWaitFailureWithoutAdvancingTime() async {
        let failure = Refusal(field: "wait")
        let clock = ScheduledClock { _ in throw failure }
        let start = clock.now
        let error = await #expect(throws: Refusal.self) { try await clock.sleep(for: .seconds(1)) }
        #expect(error == failure)
        #expect(clock.now == start)
    }

    @Test func releasingAnEarlierSleepAfterALaterSleepPreservesTheLaterInstant() async throws {
        let early = Duration.seconds(1)
        let late = early * 2
        let (waiting, announce) = AsyncStream<Duration>.makeStream()
        let (release, resume) = AsyncStream<Never>.makeStream()
        let clock = ScheduledClock { remaining in
            switch remaining {
            case early:
                announce.yield(remaining)
                announce.finish()
                var gate = release.makeAsyncIterator()
                _ = await gate.next(isolation: #isolation)
            default: ()
            }
        }
        let start = clock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await clock.sleep(until: start.advanced(by: early), tolerance: nil) }
            try #require(await waiting.first { _ in true } == early)
            #expect(clock.now == start)
            try await clock.sleep(until: start.advanced(by: late), tolerance: nil)
            resume.finish()
            try await group.waitForAll()
        }
        #expect(start.duration(to: clock.now) == late)
    }
}
