internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectsOracleTests {

    // --- [CHAINS]

    @EffectChain private static func layeredBackdrop(withRelief: Bool) -> EffectChain {
        EffectChain(BlurEffect.backdrop(radius: 14), id: "background")
        withRelief ? EffectChain.buildExpression(WarpEffect.embossRelief()) : EffectChain.buildBlock()
        EffectChain(BlurEffect.backdrop(radius: 14), id: "foreground")
    }

    @Test func surfaceEffectsKeepTheirIdentityWhenTheMiddleLayerOrTransparencyChanges() {
        let withoutRelief = Self.layeredBackdrop(withRelief: false)
        let withRelief = Self.layeredBackdrop(withRelief: true)
        let backdrops = withoutRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let layers = withRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let opaque = withRelief.resolvedPasses(context: EffectContext(reduceTransparency: true), budget: .full).map(\.id)

        expectNoDifference(Set(backdrops).count, 2)
        expectNoDifference(layers.filter { backdrops.contains($0) }, backdrops)
        expectNoDifference(opaque, layers)
    }

    // --- [BUDGETS]

    @Test(arguments: [(24, Float(24)), (120, 60)]) func resolvedBudgetCapsSurfaceCadence(_ requested: Int, _ expected: Float) {
        let budget = EffectBudget.resolve(renderActivity: .throttled(hz: requested), thermalState: .nominal, lowPowerMode: false)
        let surface = MetalSurfaceConfiguration(preferredFrameRateRange: CAFrameRateRange(minimum: 90, maximum: 120, preferred: 120))
        let cadence = surface.resolvedFrameRateRange(renderActivity: .active, budget: budget)
        expectNoDifference(cadence.minimum, expected)
        expectNoDifference(cadence.maximum, expected)
        expectNoDifference(cadence.preferred, expected)
    }

    @Test func burstRespectsMotionAndThermalLimits() {
        let burst = CelebrationBurst(startTime: 0)
        let reduced = EffectBudget.resolve(motionPolicy: .reduced, thermalState: .nominal, lowPowerMode: false)
        let disabled = EffectBudget.resolve(motionPolicy: .disabled, thermalState: .nominal, lowPowerMode: false)
        let critical = EffectBudget.resolve(motionPolicy: .disabled, thermalState: .critical, lowPowerMode: false)
        expectNoDifference(burst.passes(context: .idle, budget: .full).count, 1)
        expectNoDifference(burst.passes(context: .idle, budget: reduced).count, 0)
        expectNoDifference(burst.passes(context: .idle, budget: disabled).count, 0)
        #expect(!critical.permitsShaders)
    }

    @Test func aCountOfACallerStaysWithinOneFrame() throws {
        let wave = WarpEffect.waveEquation(WarpEffect.Wave(count: .max), rate: 1).draw(in: CGSize(width: 100, height: 100), context: .idle, budget: .full)
        let waves = wave.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: WaveParameters.self).count }
        let studio = MaterialLighting(samples: .max).studio(in: .idle).withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: FinishStudioRecord.self).samples }
        expectNoDifference(EffectBudget(maxBlurTaps: .max).maxBlurTaps, 256)
        expectNoDifference(waves, 64)
        expectNoDifference(studio, 256)
        #expect(throws: RenderingError.unmet(.capacity(255, limit: 64))) { try FinishingStipple(dotCount: 10, radius: 1...2, rounds: 255, ink: .black, paper: .white) }
    }

    @Test(arguments: [(256, 256), (1_920, 1_080), (3_840, 2_160), (16_384, 16_384)]) func aSolverStaysWithinOneShortCommand(_ width: Int, _ height: Int) {
        let sweeps = FieldSimulation.mostSweeps(width: width, height: height)
        #expect((1...256).contains(sweeps))
        #expect(sweeps == 1 || sweeps * width * height <= 1 << 29)
    }

    @Test(arguments: [(1, 1.0 / 60, 13), (400, 1.0 / 60, 5_143), (1, 0, 0)] as [(Float, Float, Int)]) func aFastWaveTakesTheStepsItsSpeedNeeds(_ speed: Float, _ deltaTime: Float, _ steps: Int) {
        expectNoDifference(FieldSimulation.Wave(speed: speed).pace(over: 540, deltaTime: deltaTime).steps, steps)
    }

    @Test(arguments: [EffectChain.buildExpression(FieldEffect.lightning()), .buildExpression(MediaEffect.blockGlitch()), .buildExpression(FieldEffect.lightning().limited(mix: 0.5))])
    func nothingFlashesForAPersonWhoAskedForNoFlashes(_ effect: EffectChain) {
        #expect(effect.withoutFlashes != effect)
        #expect(effect.withoutFlashes.withoutFlashes == effect.withoutFlashes)
        expectNoDifference(effect.withoutFlashes.resolvedPasses(context: .idle, budget: .full).map(\.id), effect.resolvedPasses(context: .idle, budget: .full).map(\.id))
        let bolt = FieldEffect.lightning().withoutFlashes
        let records = [0, 0.1, 0.35].map { time in bolt.draw(in: CGSize(width: 100, height: 100), context: EffectContext(time: time), budget: .full).record }
        #expect(records.allSatisfy { record in record == records[0] })
    }

    // --- [BLURS]

    @Test(arguments: [(8, nil, 1), (20, nil, 0.5), (12, 4, 1), (3, 9, 1)] as [(CGFloat, CGFloat?, Double)]) func aGaussianIsAsWideInAViewAsInATexture(
        _ radius: CGFloat, _ sigma: CGFloat?, _ sampleScale: Double
    ) {
        let budget = EffectBudget(sampleScale: sampleScale)
        let blur = BlurEffect.gaussian(radius: radius, sigma: sigma)
        let size = CGSize(width: 100, height: 100)
        let drawn = blur.draw(in: size, context: .idle, budget: budget).record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: GaussianBlurRecord.self) }
        let system: CGFloat? =
            switch blur.inlinePass(in: size, context: .idle, budget: budget) {
            case .gaussianBlur(let radius): radius
            case .color, .distortion, .layer: nil
            }
        expectNoDifference(system, drawn.radius < 2 * drawn.sigma ? nil : CGFloat(drawn.sigma))
    }

    // --- [LUMINANCE]

    @Test func lumaHysteresisDeadband() {
        var hysteresis = LumaHysteresis(initial: .dark)
        let step1 = hysteresis.update(luminance: 0.55) == .dark
        let step2 = hysteresis.update(luminance: 0.60) == .light
        let step3 = hysteresis.update(luminance: 0.45) == .light
        let step4 = hysteresis.update(luminance: 0.40) == .dark
        let step5 = hysteresis.update(luminance: .nan) == .dark
        #expect(step1)
        #expect(step2)
        #expect(step3)
        #expect(step4)
        #expect(step5)
    }
}
