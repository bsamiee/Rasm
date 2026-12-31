internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct EffectFlashesTests {
    enum Flash: String, CaseIterable, Codable { case lightning, glitch, limited, chain }

    @Test(arguments: Flash.allCases) func anEffectWithoutFlashesShowsOnePictureAtAnyTime(_ flash: Flash) async throws {
        let effect: any ComputeEffect =
            switch flash {
            case .lightning: Lightning()
            case .glitch: BlockGlitch()
            case .limited: Lightning().limited(mix: 0.5)
            case .chain: ImageEffectChain([Grade([.exposure(stops: 1)]), Lightning()])
            }
        let source = try GPU.current.device.texture(.rgba16, 96, 64) { x, y in SIMD4<Float16>(Float16(x) / 96, Float16(y) / 64, 0.5, 1) }
        func pictures(of effect: any ComputeEffect) async throws -> [Raster<SIMD4<Float16>>] {
            func shown(at time: Double) async throws -> Raster<SIMD4<Float16>> { try await effect.drawn(over: source, as: .rgba16, context: EffectContext(time: time)) }
            return try await [shown(at: 0), shown(at: 0.1), shown(at: 0.35)]
        }
        let (flashing, steady) = (try await pictures(of: effect), try await pictures(of: effect.withoutFlashes))
        flashing.dropFirst().forEach { later in #expect(later != flashing[0], "The effect shows no flash to leave out") }
        try steady.dropFirst().forEach { later in try later.expect(matches: steady[0], within: 0, "The effect still flashes") }
    }
}
