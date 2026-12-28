internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct EffectFlashesTests {
    @Test(arguments: [Lightning(), MediaEffect.BlockGlitch(), MediaEffect.Flicker(), Lightning().limited(mix: 0.5), ImageEffectChain([ColorGradeEffect.Blend(), Lightning()])] as [any ComputeEffect])
    func anEffectWithoutFlashesShowsOnePictureAtAnyTime(_ effect: any ComputeEffect) async throws {
        let source = try GPU.current.device.texture(.rgba16, 96, 64) { x, y in SIMD4<Float16>(Float16(x) / 96, Float16(y) / 64, 0.5, 1) }
        func pictures(of effect: any ComputeEffect) async throws -> [Raster<SIMD4<Float16>>] {
            func shown(at time: Double) async throws -> Raster<SIMD4<Float16>> { try await effect.drawn(over: source, as: .rgba16, context: EffectContext(time: time)) }
            return try await [shown(at: 0), shown(at: 0.1), shown(at: 0.35)]
        }
        let (flashing, steady) = (try await pictures(of: effect), try await pictures(of: effect.withoutFlashes))
        #expect(flashing[1] != flashing[0] && flashing[2] != flashing[0], "The effect shows no flash to leave out")
        #expect(steady[1] == steady[0] && steady[2] == steady[0], "The effect still flashes")
    }
}
