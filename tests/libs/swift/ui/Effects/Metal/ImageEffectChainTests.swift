internal import Color
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageEffectChainTests {
    @Test(arguments: [(EffectBudget.full, false, SIMD4<UInt8>(128, 128, 128, 255)), (.full, true, SIMD4(255, 255, 255, 255)), (.minimal, false, SIMD4(0, 255, 0, 255))])
    func aChainAppliesInOrderTheEffectsItsBudgetAndItsViewerPermit(_ budget: EffectBudget, _ reduceTransparency: Bool, _ expected: SIMD4<UInt8>) async throws {
        let source = try GPU.current.device.texture(.rgba8, 9, 7) { _, _ in SIMD4<UInt8>(0, 255, 0, 255) }
        let black = Grade([try .fill(.black)])
        let chain = ImageEffectChain {
            black
            LayerBody(styles: [.fill(.white)])
            BackdropBlur(blur: Blur(radius: 0), saturation: 1, brightness: 0.5, tint: .white)
        }
        let drawn = try await chain.drawn(over: source, as: .rgba8, context: EffectContext(reduceTransparency: reduceTransparency), budget: budget)
        #expect(drawn[4, 3].maximumDifference(from: expected) <= 1)
    }
}
