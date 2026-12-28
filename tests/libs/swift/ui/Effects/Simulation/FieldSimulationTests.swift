internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FieldSimulationTests {
    @Test(arguments: [(256, 256), (1_920, 1_080), (3_840, 2_160), (16_384, 16_384)]) func aSolverStaysWithinOneShortCommand(_ width: Int, _ height: Int) {
        let sweeps = FieldSimulation.mostSweeps(width: width, height: height)
        #expect((1...256).contains(sweeps))
        #expect(sweeps == 1 || sweeps * width * height <= 1 << 29)
    }
}
