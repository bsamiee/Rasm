internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Screen: Sendable {
    private let state: Mutex<(level: Float?, writes: [Float])>

    init(_ level: Float?) { state = Mutex((level, [])) }

    var writes: [Float] { state.withLock(\.writes) }

    func dimmer(_ clock: HeldClock) -> BacklightDimmer {
        BacklightDimmer(clock: clock, read: { [self] in state.withLock(\.level) }, write: { [self] level in state.withLock { held in held = (level, held.writes + [level]) } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct BacklightTests {
    @Test func aSecondStepStartsFromWhereTheFirstIsGoingAndWritesAlone() async throws {
        let screen = Screen(0.5)
        let (pauses, pause) = Call<Duration, Void>.held()
        let dimmer = screen.dimmer(HeldClock(pause: pause))
        async let first = dimmer.step(by: 0.25)
        let firstPause = try #require(await pauses.first { _ in true })
        async let second = dimmer.step(by: 0.125)
        let secondPause = try #require(await pauses.first { _ in true })
        firstPause.answer()
        let goal = try await first
        let writes = screen.writes.count
        secondPause.answer()
        async let _ = pauses.forEach { call in call.answer() }
        let goals = try await [goal, second]
        expectNoDifference(goals, [0.75, 0.875])
        expectNoDifference(writes, 2)
        expectNoDifference(screen.writes.last, 0.875)
    }

    @Test(arguments: [(0.5, 0.5625, 6), (0.5, 0.4375, 6), (0, 1, 18), (0.97, 1.5, 5), (0.5, 0.5, 0)] as [(Float, Float, Int)]) func aLargerChangeTakesLongerAndNeverTurnsBack(
        start: Float, target: Float, count: Int
    ) async throws {
        let (screen, waits) = (Screen(start), Recorded<Duration>())
        let end = try await screen.dimmer(HeldClock { duration in waits.append(duration) }).move(to: target)
        expectNoDifference(end, min(target, 1))
        expectNoDifference([screen.writes.count, waits.elements.count], [count, max(0, count - 1)])
        expectNoDifference(screen.writes, screen.writes.sorted { first, second in (first < second) == (start < target) })
        expectNoDifference(screen.writes.last, count == 0 ? nil : end)
    }

    @Test func aScreenWithNoLevelIsLeftAlone() async throws {
        let screen = Screen(nil)
        let goal = try await screen.dimmer(HeldClock()).step(by: 0.0625)
        expectNoDifference(goal, nil)
        expectNoDifference(screen.writes, [])
    }
}
