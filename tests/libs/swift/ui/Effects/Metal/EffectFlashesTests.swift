internal import Fixtures
internal import Imaging
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct EffectFlashesTests {
    @Test(arguments: [Lightning(), BlockGlitch(), Lightning().limited(mix: 0.5), ImageEffectChain([Grade([.exposure(stops: 1)]), Lightning()])] as [any ComputeEffect])
    func anEffectWithoutFlashesShowsOnePictureAtAnyTime(_ effect: any ComputeEffect) async throws {
        let source = try GPU.current.coordinates(96, 64)
        func pictures(of effect: any ComputeEffect) async throws -> [Raster<SIMD4<Float16>>] {
            func shown(at time: Double) async throws -> Raster<SIMD4<Float16>> { try await effect.drawn(over: source, as: .rgba16, context: EffectContext(time: time)) }
            return try await [shown(at: 0), shown(at: 0.1), shown(at: 0.35)]
        }
        let (flashing, steady) = (try await pictures(of: effect), try await pictures(of: effect.withoutFlashes))
        flashing.dropFirst().forEach { later in #expect(later != flashing[0], "The effect shows no flash to leave out") }
        try steady.dropFirst().forEach { later in try later.expect(matches: steady[0], within: 0, "The effect still flashes") }
    }
}
