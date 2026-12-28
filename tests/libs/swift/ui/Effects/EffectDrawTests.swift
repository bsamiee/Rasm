internal import CoreGraphics
internal import CustomDump
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Client_glow: BitwiseCopyable {
    var light = SIMD4<Float>.one
    var radius: Float = 4
}

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectDrawTests {
    @Test func aNumberThatIsNoneIsRefusedByTheNameOfItsControl() {
        let frame = EffectFrame(size: CGSize(width: 10, height: 10))
        expectNoDifference(EffectDraw(Client_glow()).inline(in: frame).refusal, nil)
        expectNoDifference(
            EffectDraw(Client_glow(radius: .nan)).inline(in: frame).refusal,
            .refused(.init(.invalid, at: "Client_glow.radius", stating: "radius of Client_glow is not a number")))
        expectNoDifference(
            EffectDraw(Client_glow()).limited(by: EffectLimit(mix: Varying(.nan))).inline(in: frame).refusal,
            .refused(.init(.invalid, at: "effect_placement.mix", stating: "Mix is not a number")))
    }

    @Test func aNumberPastItsRangeDrawsAsItsLimitAndIsNamedOnceForAWholeChain() {
        let frame = EffectFrame(size: CGSize(width: 10, height: 10))
        let sprung = Blur(steadiness: 1.01)
        expectNoDifference(sprung.draws(in: frame).map(\.record), Blur(steadiness: 1).draws(in: frame).map(\.record))
        expectNoDifference(
            EffectChain { sprung.limited(mix: 2) }.refusals(in: frame),
            [
                .init(.outside(0...1), at: "imaging_path_blur.steadiness", stating: "Steadiness is 1.01, and takes 0 to 1"),
                .init(.outside(0...1), at: "mix", stating: "Mix is 2, and takes 0 to 1")
            ])
    }
}
