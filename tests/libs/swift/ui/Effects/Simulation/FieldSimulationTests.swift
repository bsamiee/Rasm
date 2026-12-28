internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FieldSimulationTests {
    @Test(arguments: [(256, 256), (1_920, 1_080), (3_840, 2_160), (16_384, 16_384)]) func aSolverStaysWithinOneShortCommand(_ width: Int, _ height: Int) {
        let sweeps = FieldSimulation.mostSweeps(width: width, height: height)
        #expect((1...256).contains(sweeps))
        #expect(sweeps == 1 || sweeps * width * height <= 1 << 29)
    }

    @Test(arguments: [(1, 1.0 / 60), (400, 1.0 / 60), (1, 0)] as [(Float, Float)]) func aWaveIsSteppedOftenEnoughToStayStableOnASquareGrid(_ speed: Float, _ deltaTime: Float) {
        let steps = Double(FieldSimulation.Wave(speed: speed).pace(over: 540, deltaTime: deltaTime).steps)
        let fewest = Double(speed) * 540 * Double(deltaTime) * 2.0.squareRoot()
        #expect(steps >= fewest)
        #expect(steps <= 1.05 * fewest + 1)
    }
}
