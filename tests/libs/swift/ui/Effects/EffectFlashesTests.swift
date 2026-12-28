internal import CustomDump
internal import Interface
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectFlashesTests {
    @Test(arguments: [Lightning(), MediaEffect.BlockGlitch(), MediaEffect.Flicker(), Lightning().limited(mix: 0.5)] as [any InlineSurfaceEffect])
    func anEffectWithoutFlashesAsksForNoFramesAndKeepsItsPlace(_ source: any InlineSurfaceEffect) {
        let effect = EffectChain.buildExpression(source)
        let steady = effect.withoutFlashes
        #expect(effect.drivers.contains(.clock))
        #expect(!steady.drivers.contains(.clock))
        expectNoDifference(steady.resolvedPasses(context: .idle, budget: .full).map(\.id), effect.resolvedPasses(context: .idle, budget: .full).map(\.id))
    }

    @Test func lightningStrikesNoMoreThanTheThreeTimesASecondWCAGAllows() {
        let storm = Lightning()
        #expect(storm.flashesPerSecond * Double(storm.strokes) <= 3)
    }
}
