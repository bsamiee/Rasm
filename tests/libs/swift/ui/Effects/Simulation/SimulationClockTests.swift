internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SimulationClockTests {
    @Test(arguments: [(0.05, 0.05), (0.1, 0.1), (0.6, 0.1)]) func aHitchMovesASimulationByItsLongestLagAlone(gap: Double, lag: Double) throws {
        let clock = SimulationClock(mostLag: 0.1)
        var shown = SolverCourse(by: clock, from: SolverCourse.State(step: SimulationStep(index: 60, time: 1, seconds: 1.0 / 60), start: 0))
        let found = try shown.way(to: 1 + gap)
        let way = try #require(found)
        let next = try #require(shown.steps(along: way, until: 1 + gap).first)
        #expect(abs(1 + gap - (next.time - next.seconds) - lag) < 1e-9)
    }
}
