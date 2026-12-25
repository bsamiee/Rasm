internal import Clocks
internal import Concurrency
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func endless(_ value: Int, ended: Deferred<Int, Never>) -> @Sendable () async throws(Refusal) -> Int {
    { () async throws(Refusal) in
        _ = await Deferred<Void, Never>().outcome()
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
        let ended = Deferred<Int, Never>()
        let bounded = Task.immediate { try await Task.withDeadline(clock.now.advanced(by: .seconds(5)), clock: clock, endless(1, ended: ended)) }
        await clock.advance(by: .seconds(4))
        #expect(!ended.isResolved)
        await clock.advance(by: .seconds(1))
        let value = try await bounded.value
        #expect(value == nil)
        #expect(ended.isResolved)
    }

    @Test(arguments: [(Duration.seconds(4), 1), (.seconds(5), nil)] as [(Duration, Int?)]) func answersWithWorkFinishedBeforeTheDeadline(spent: Duration, expected: Int?) async {
        let clock = HeldClock { _ in _ = await AsyncStream<Void>.makeStream().stream.first { _ in true } }
        let value = await Task.withDeadline(clock.now.advanced(by: .seconds(5)), clock: clock) {
            clock.advance(by: spent)
            return 1
        }
        #expect(value == expected)
    }

    @Test(arguments: [Duration.zero, .seconds(-1)]) func startsNoWorkAtAReachedDeadline(remaining: Duration) async {
        let clock = TestClock()
        let starts = Atomic(0)
        let value: Void? = await Task.withDeadline(clock.now.advanced(by: remaining), clock: clock) { starts.add(1, ordering: .relaxed) }
        #expect(value == nil)
        #expect(starts.load(ordering: .relaxed) == 0)
    }
}
