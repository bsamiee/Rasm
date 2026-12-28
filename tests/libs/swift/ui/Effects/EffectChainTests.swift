internal import CustomDump
internal import Interface
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectChainTests {
    @EffectChain private static func layeredBackdrop(withRelief: Bool) -> EffectChain {
        EffectChain(BlurEffect.Backdrop(radius: 14), id: "background")
        withRelief ? EffectChain.buildExpression(WarpEffect.Emboss()) : EffectChain.buildBlock()
        EffectChain(BlurEffect.Backdrop(radius: 14), id: "foreground")
    }

    @Test func effectsKeepTheirIdentityWhenTheOneBetweenThemOrTransparencyChanges() {
        let withoutRelief = Self.layeredBackdrop(withRelief: false)
        let withRelief = Self.layeredBackdrop(withRelief: true)
        let backdrops = withoutRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let layers = withRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let opaque = withRelief.resolvedPasses(context: EffectContext(reduceTransparency: true), budget: .full).map(\.id)

        expectNoDifference(Set(backdrops).count, 2)
        expectNoDifference(layers.filter { backdrops.contains($0) }, backdrops)
        expectNoDifference(opaque, layers)
    }
}
