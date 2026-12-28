internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SimulationClockTests {
    @Test(arguments: [(0.05, 0.05), (0.1, 0.1), (0.6, 0.1)]) func aHitchMovesASimulationByItsLongestLagAlone(gap: Double, lag: Double) throws {
        let clock = SimulationClock(mostLag: 0.1)
        let shown = SimulationClock.Timeline().reaching(SimulationStep(index: 60, time: 1, seconds: 1.0 / 60))
        let steps = shown.moves(to: 1 + gap, by: clock).compactMap { move, _ -> SimulationStep? in
            switch move {
            case .take(let step): step
            case .restore, .keep: nil
            }
        }
        let next = try #require(steps.first)
        #expect(abs(1 + gap - (next.time - next.seconds) - lag) < 1e-9)
    }
}
