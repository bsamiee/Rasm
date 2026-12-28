internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct BlurTests {
    @Test func aBlurOfAViewReadsOneAxisAtATime() {
        let passes = EffectChain.buildExpression(Blur(radius: 12)).inlinePasses(in: EffectFrame(size: CGSize(width: 100, height: 100)))
        expectNoDifference(passes.map { pass in pass.configuration?.reach }, [CGSize(width: 12, height: 0), CGSize(width: 0, height: 12)])
    }
}
