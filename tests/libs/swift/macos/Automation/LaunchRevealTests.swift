internal import CustomDump
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct LaunchRevealTests {
    private static let start = ContinuousClock.now

    private func unhides(_ states: [(second: Int, hidden: Bool, active: Bool)]) -> [Bool] {
        states.reduce(into: (watch: LaunchReveal?.some(LaunchReveal(ends: Self.start.advanced(by: .seconds(60)))), unhides: [Bool]())) { held, state in
            let step = held.watch?.next(hidden: state.hidden, active: state.active, at: Self.start.advanced(by: .seconds(state.second)))
            held = (step?.watching, held.unhides + [step?.unhides ?? false])
        }.unhides
    }

    @Test func undoesOneHideOfAnApplicationThatReadShownAfterItsLaunch() {
        expectNoDifference(unhides([(1, false, false), (5, true, false), (6, false, false), (7, true, false)]), [false, true, false, false])
    }

    @Test func leavesAnApplicationHiddenOnceItWasInFront() { expectNoDifference(unhides([(1, false, true), (2, true, false)]), [false, false]) }

    @Test(arguments: [(59, true), (60, false)]) func leavesAnApplicationHiddenPastTheLimit(second: Int, unhidden: Bool) { expectNoDifference(unhides([(second, true, false)]), [unhidden]) }
}
