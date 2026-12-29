internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct BacklightTests {
    @Test func aSecondStepStartsFromWhereTheFirstIsGoing() async throws {
        let level = Mutex<Float>(0.5)
        let (pauses, pause) = Call<Duration, Void>.held()
        let dimmer = BacklightDimmer(clock: HeldClock(pause: pause), read: { level.withLock(\.self) }, write: { value in level.withLock { stored in stored = value } })

        async let first = dimmer.step(by: 0.25)
        let firstPause = try #require(await pauses.first { _ in true })
        async let second = dimmer.step(by: 0.125)
        let secondPause = try #require(await pauses.first { _ in true })
        firstPause.answer()
        secondPause.answer()
        let answering = Task { await pauses.forEach { call in call.answer() } }
        defer {
            answering.cancel()
            await answering.value
        }

        let goals = try await [first, second]
        expectNoDifference(goals, [0.75, 0.875])
        expectNoDifference(level.withLock(\.self), 0.875)
    }

    @Test func aStepEndsAtTheBrightestLevel() async throws {
        let level = Mutex<Float>(0.97)
        let dimmer = BacklightDimmer(clock: HeldClock(), read: { level.withLock(\.self) }, write: { value in level.withLock { stored in stored = value } })
        let goal = try await dimmer.step(by: 0.0625)
        expectNoDifference(goal, 1)
        expectNoDifference(level.withLock(\.self), 1)
    }

    @Test func aScreenWithNoLevelIsLeftAlone() async throws {
        try await confirmation(expectedCount: 0) { wrote in
            let dimmer = BacklightDimmer(clock: HeldClock(), read: { nil }, write: { _ in wrote() })
            let goal = try await dimmer.step(by: 0.0625)
            expectNoDifference(goal, nil)
        }
    }

    @Test(arguments: [(0.5, 0.5625, 6), (0.5, 0.4375, 6), (0, 1, 18)] as [(Float, Float, Int)]) func aLargerStepTakesLongerAndNeverTurnsBack(start: Float, end: Float, count: Int) {
        let levels = BacklightDimmer.Transition().levels(from: start, to: end)
        expectNoDifference(levels.count, count)
        expectNoDifference(levels.last, end)
        #expect(zip(levels, levels.dropFirst()).allSatisfy { first, second in first == second || (first < second) == (start < end) })
    }
}
