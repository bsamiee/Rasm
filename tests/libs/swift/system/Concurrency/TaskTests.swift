internal import Clocks
internal import Concurrency
internal import Synchronization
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
        await #expect(throws: Refusal(field: "rival")) { try await Task.race(endless(1, ended: ended), against: { .failure(Refusal(field: "rival")) }) }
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

    @Test func expiresAtTheDeadlineAndCancelsTheWork() async throws {
        let clock = TestClock()
        let started = Deferred<Void, Never>()
        let ended = Deferred<Int, Never>()
        let bounded = Task.immediate { try await Task.withDeadline(in: .seconds(5), clock: clock, endless(1, started: started, ended: ended)) }
        _ = await started.outcome()
        await clock.advance(by: .seconds(4))
        #expect(!ended.isResolved)
        await clock.advance(by: .seconds(1))
        let value = try await bounded.value
        #expect(value == nil)
        #expect(ended.isResolved)
    }

    private static let boundaries: [(Duration, Result<Int, Refusal>, Result<Int?, Refusal>)] = [
        (.seconds(4), .success(1), .success(1)), (.seconds(4), .failure(Refusal(field: "work")), .failure(Refusal(field: "work"))), (.seconds(5), .success(1), .success(nil)),
        (.seconds(5), .failure(Refusal(field: "work")), .success(nil))
    ]

    @Test(arguments: boundaries) func expiresAtEqualityEvenWhenTheTimerHasNotReturned(spent: Duration, work: Result<Int, Refusal>, expected: Result<Int?, Refusal>) async {
        let clock = HeldClock { _ in try await Task.waitForCancellation() }
        let outcome = await Result { () async throws(Refusal) in
            try await Task.withDeadline(in: .seconds(5), clock: clock) { () async throws(Refusal) -> Int in
                clock.advance(by: spent)
                return try work.get()
            }
        }
        #expect(outcome == expected)
    }

    @Test(arguments: [Duration.zero, .seconds(-1)]) func startsNoWorkWithoutTimeForIt(remaining: Duration) async {
        let clock = TestClock()
        let starts = Atomic(0)
        let value: Void? = await Task.withDeadline(in: remaining, clock: clock) { starts.add(1, ordering: .relaxed) }
        #expect(value == nil)
        #expect(starts.load(ordering: .relaxed) == 0)
    }
}
