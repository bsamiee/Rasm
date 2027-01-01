internal import CoreGraphics
internal import CustomDump
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct BlurTests {
    @Test func aBlurOfAViewReadsOneAxisAtATime() {
        let passes = EffectChain { Blur(radius: 12) }.inlinePasses(in: EffectFrame(size: .square(100)))
        expectNoDifference(passes.map { pass in pass.configuration?.reach }, [CGSize(width: 12, height: 0), CGSize(width: 0, height: 12)])
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, -1]) func splittingTheAxesDoesNotTurnAnInvalidRadiusIntoMotion(radius: Double) throws {
        let frame = EffectFrame(size: CGSize(width: 120, height: 60))
        let blur = Blur(radius: 4, across: .points(radius))
        let passes = EffectChain { blur }.inlinePasses(in: frame)
        let failure = try #require(passes.first?.refusal)
        #expect(failure.refusal?.place == "radius")
        #expect(passes.count == 1)
    }
}
