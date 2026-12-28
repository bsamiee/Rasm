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
            .refused(.refused(.init(.invalid, at: "Client_glow.radius", stating: "radius of Client_glow is not a number"))))
        expectNoDifference(
            EffectDraw(Client_glow()).limited(by: EffectLimit(mix: Varying(.nan))).inline(in: frame).refusal,
            .refused(.refused(.init(.invalid, at: "effect_placement.mix", stating: "mix of effect_placement is not a number"))))
    }
}
