internal import CustomDump
internal import Interface
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectChainTests {
    @EffectChain private static func layeredBackdrop(withRelief: Bool) -> EffectChain {
        EffectChain(BackdropBlur(saturation: 1), id: "background")
        withRelief ? EffectChain.buildExpression(Emboss()) : EffectChain.buildBlock()
        EffectChain(BackdropBlur(saturation: 1), id: "foreground")
    }

    @Test func effectsKeepTheirIdentityWhenTheOneBetweenThemOrTransparencyChanges() {
        let withoutRelief = Self.layeredBackdrop(withRelief: false)
        let withRelief = Self.layeredBackdrop(withRelief: true)
        let backdrops = withoutRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let layers = withRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let reduced = EffectContext(reduceTransparency: true)
        let opaque = withRelief.settled(in: reduced).resolvedPasses(context: reduced, budget: .full).map(\.id)

        expectNoDifference(Set(backdrops).count, backdrops.count)
        expectNoDifference(layers.filter { backdrops.contains($0) }, backdrops)
        expectNoDifference(layers.filter { opaque.contains($0) }, opaque)
        expectNoDifference(opaque.count, 3)
    }

    @Test func aChainShowsEachOfItsSteps() {
        let chain = EffectChain {
            ParticleSystem.celebration(at: 0)
            ParticleSystem.snow
        }
        expectNoDifference(chain.steps.map { step in step.resolvedPasses(context: .idle, budget: .full).count }, [1, 2])
        expectNoDifference(chain.steps.last, chain)
    }
}
