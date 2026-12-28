internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageEffectChainTests {
    @Test(arguments: [(EffectBudget.full, false, SIMD4<UInt8>(128, 128, 128, 255)), (.full, true, SIMD4(0, 0, 0, 255)), (.minimal, false, SIMD4(0, 255, 0, 255))])
    func aChainAppliesInOrderTheEffectsItsBudgetAndItsViewerPermit(_ budget: EffectBudget, _ reduceTransparency: Bool, _ expected: SIMD4<UInt8>) async throws {
        let source = try GPU.current.device.texture(.rgba8, 9, 7) { _, _ in SIMD4<UInt8>(0, 255, 0, 255) }
        let chain = ImageEffectChain {
            ColorGradeEffect.Blend(color: .black, opacity: 1)
            GlassEffect.Clear(cornerRadii: .zero, tint: .white, tintOpacity: 1, rimOpacity: 0, frost: 0, specularStrength: 0)
            BlurEffect.Backdrop(radius: 0, saturation: 1, brightness: 0.5)
        }
        let drawn = try await chain.drawn(over: source, as: .rgba8, context: EffectContext(reduceTransparency: reduceTransparency), budget: budget)
        #expect(drawn[4, 3].maximumDifference(from: expected) <= 1)
    }
}
