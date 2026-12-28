internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct BlurEffectTests {
    @Test(arguments: [(8, nil), (20, nil), (12, 4), (3, 9)] as [(CGFloat, CGFloat?)]) func aGaussianIsAsWideInAViewAsInATexture(_ radius: CGFloat, _ sigma: CGFloat?) {
        let budget = EffectBudget.full
        let blur = BlurEffect.Gaussian(radius: radius, sigma: sigma)
        let size = CGSize(width: 100, height: 100)
        let drawn = unsafe blur.draw(in: size, context: .idle, budget: budget).record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shader_field_blur.self) }
        let system: CGFloat? =
            switch blur.inlinePass(in: size, context: .idle, budget: budget) {
            case .gaussianBlur(let radius): radius
            case .color, .distortion, .layer, .unsupported: nil
            }
        let deviation = CGFloat(drawn.deviation * drawn.radius.value)
        expectNoDifference(system == nil, CGFloat(drawn.radius.value) < 2 * deviation)
        #expect(abs((system ?? deviation) - deviation) < 1e-4)
    }
}
