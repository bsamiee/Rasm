internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GainMapTests {
    @Test func aSharedCodeFeedsTheGainOfEachChannel() async throws {
        let device = try GPU.current.device
        let codes = try device.texture(.rgba32, 1, 1) { _, _ in SIMD4<Float>.one }
        let gray = try device.texture(.rgba32, 1, 1) { _, _ in SIMD4<Float>(0.25, 0.25, 0.25, 1) }
        let map = GainMap(image: .texture(codes), minimumLogGain: .zero, maximumLogGain: SIMD3(0, 1, 2), headroom: 1...4, standardOffset: .zero, hdrOffset: .zero)
        let drawn = try await map.drawn(over: gray, as: .rgba32, context: EffectContext(destination: .extendedLinearSRGB, headroom: 4))
        let expected = SIMD4<Float>(0.25, 0.5, 1, 1)
        #expect(drawn[0, 0].snapped(to: expected, within: 1e-3) == expected)
    }
}
