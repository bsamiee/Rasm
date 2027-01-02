internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Screen: Sendable {
    private let state: Mutex<(level: Float?, writes: [Float])>

    init(_ level: Float?) { state = Mutex((level, [])) }

    var writes: [Float] { state.withLock(\.writes) }

    func edit(of light: Backlight) throws(WindowServerError) -> Backlight.Edit {
        try Backlight.Edit(of: light, from: state.withLock(\.level) ?? 0) { [self] level in state.withLock { held in held = (level, held.writes + [level]) } }
    }

    func dimmer(_ clock: HeldClock) -> BacklightDimmer {
        BacklightDimmer(
            clock: clock, transition: .init(every: .seconds(1) / 60), read: { [self] in state.withLock(\.level) },
            write: { [self] level in state.withLock { held in held = (level, held.writes + [level]) } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct BacklightTests {

    // --- [EDITS]

    @Test(arguments: [(false, [0.75, 1, 0.5]), (true, [0.75, 1])] as [(Bool, [Float])]) func anEditPutsBackTheLevelItOpenedOnUnlessItIsKept(keeps: Bool, writes: [Float]) throws {
        let screen = Screen(0.5)
        let edit = try screen.edit(of: .keyboard(keeps ? 1 : 2))
        try edit.apply(0.75)
        try edit.apply(1)
        try keeps ? edit.commit() : edit.restore()
        expectNoDifference(screen.writes, writes)
        #expect(throws: WindowServerError.notOpen) { try edit.apply(0.25) }
        #expect(throws: WindowServerError.notOpen) { try edit.restore() }
        expectNoDifference(screen.writes, writes)
    }

    @Test func aNewerEditOfOneLightTakesItFromTheOlder() throws {
        let screen = Screen(0.5)
        let first = try screen.edit(of: .keyboard(3))
        try first.apply(0.75)
        let second = try screen.edit(of: .keyboard(3))
        #expect(throws: WindowServerError.notOpen) { try first.restore() }
        try second.restore()
        expectNoDifference(screen.writes, [0.75, 0.75])
    }

    @Test func aRefusedRestoreCanBeTriedAgain() throws {
        let refusals = Mutex([WindowServerError.unanswered])
        let edit = try Backlight.Edit(of: .keyboard(4), from: 0.5) { _ throws(WindowServerError) in
            let refusal = refusals.withLock { $0.popLast() }
            try WindowServerError.require(refusal == nil, .unanswered)
        }
        #expect(throws: WindowServerError.unanswered) { try edit.restore() }
        try edit.restore()
        #expect(throws: WindowServerError.notOpen) { try edit.commit() }
    }

    // --- [STEPS]

    @Test func aSecondStepStartsFromWhereTheFirstIsGoingAndWritesAlone() async throws {
        let screen = Screen(0.5)
        let (pauses, pause) = Call<Duration, Void>.held()
        let dimmer = screen.dimmer(HeldClock(pause: pause))
        async let first = dimmer.step(by: 0.25)
        let firstPause = try await pauses.requireFirst()
        async let second = dimmer.step(by: 0.125)
        let secondPause = try await pauses.requireFirst()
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
