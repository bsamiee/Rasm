internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialGaugeTests {
    @Test(arguments: [(0...0, 0, 0), (0...0, 3, 1), (0...10, 5, 0.5), (0...10, 25, 2.5), (-.infinity...5, 1, 0)] as [(ClosedRange<Double>, Double, Double)]) func aGoalOfZeroIsFullOnceAnythingIsDone(
        _ goal: ClosedRange<Double>, _ done: Double, _ share: Double
    ) { #expect(RadialGauge(done, range: goal, width: 0.1, ramp: [.light(.one)]).share == share) }
}
