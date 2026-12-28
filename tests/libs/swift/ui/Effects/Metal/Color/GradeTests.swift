internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GradeTests {
    @Test func aMixerTakesEachChannelFromTheOnesItsRowNames() async throws {
        let source = try GPU.current.device.texture(.rgba32, 1, 1) { _, _ in SIMD4(0.125, 0.25, 0.5, 1) }
        let turn = Grade([.mixer(red: SIMD3(0, 1, 0), green: SIMD3(0, 0, 1), blue: SIMD3(1, 0, 0), offset: SIMD3(0, 0, 0.25))])
        let drawn = try await turn.drawn(over: source, as: .rgba32, context: EffectContext(destination: .extendedLinearSRGB))
        let expected = SIMD4<Float>(0.25, 0.5, 0.375, 1)
        #expect(drawn[0, 0].snapped(to: expected, within: 1e-4) == expected)
    }
}
