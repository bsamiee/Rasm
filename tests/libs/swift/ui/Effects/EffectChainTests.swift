internal import CoreGraphics
internal import CustomDump
internal import Interface
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectChainTests {
    private static func resolution(_ chain: EffectChain, in context: EffectContext = .idle) -> EffectResolution {
        EffectResolution(chain, in: EffectFrame(size: CGSize(width: 100, height: 100), context: context))
    }

    @EffectChain private static func layeredBackdrop(withRelief: Bool) -> EffectChain {
        EffectChain(BackdropBlur(saturation: 1), id: "background")
        withRelief ? EffectChain.buildExpression(Emboss()) : EffectChain.buildBlock()
        EffectChain(BackdropBlur(saturation: 1), id: "foreground")
    }

    @Test func effectsKeepTheirIdentityWhenTheOneBetweenThemOrTransparencyChanges() {
        let withoutRelief = Self.layeredBackdrop(withRelief: false)
        let withRelief = Self.layeredBackdrop(withRelief: true)
        let backdrops = Self.resolution(withoutRelief).passes.map(\.id)
        let layers = Self.resolution(withRelief).passes.map(\.id)
        let opaque = Self.resolution(withRelief, in: EffectContext(reduceTransparency: true)).passes.map(\.id)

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
        expectNoDifference(chain.steps.map { step in Self.resolution(step).passes.count }, [1, 2])
        expectNoDifference(chain.steps.last, chain)
    }

    @Test func anEffectThatEndsAsksForFramesOnlyWhileItRunsAndNamesTheNextTimeItChanges() throws {
        let ripple = Ripple(waves: [Ripple.Wave(origin: CGPoint(x: 50, y: 50), startTime: 2)])
        let window = try #require(ripple.animationWindows(in: EffectFrame(size: CGSize(width: 100, height: 100)))?.first)
        let demands = [1, 2.5, window.upperBound + 1].map { time in Self.resolution(EffectChain.buildExpression(ripple), in: EffectContext(time: time)).demand }
        expectNoDifference(demands.map(\.ticks), [false, true, false])
        expectNoDifference(demands.map(\.boundary), [2, window.upperBound, nil])
    }
}
