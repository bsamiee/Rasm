internal import Clocks
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

struct Refusal: Error, Equatable, LocalizedError {
    let field: String

    var errorDescription: String? { "Refused \(field)" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func pending(_ value: Int, cancelled: AsyncStream<Int>.Continuation) -> @Sendable () async throws(Refusal) -> Int {
    { () async throws(Refusal) -> Int in
        do { try await Task.waitForCancellation() } catch { cancelled.yield(value) }
        return value
    }
}

@Suite(.timeLimit(.minutes(1))) struct RaceTests {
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

    @Test func expiresACallbackThatNeverAnswersAtTheTimeout() async {
        let clock = ImmediateClock<Duration>()
        let outcome = await Result { () async throws(Refusal) -> Int in
            try await Task.withTimeout(.seconds(5), expired: Refusal(field: "timeout"), cancelled: Refusal(field: "cancelled"), clock: clock) { _ in nil }
        }
        expectNoDifference(outcome, .failure(Refusal(field: "timeout")))
        expectNoDifference(clock.now, ImmediateClock<Duration>.Instant(offset: .seconds(5)))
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
}
