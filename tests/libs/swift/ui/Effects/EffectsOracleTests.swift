internal import CustomDump
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import QuartzCore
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
        expectNoDifference(burst.passes(context: .idle, budget: reduced).count, 1)
        expectNoDifference(burst.passes(context: EffectContext(time: MotionScale.reducedDuration), budget: reduced).count, 0)
        expectNoDifference(burst.passes(context: .idle, budget: disabled).count, 0)
        #expect(!critical.permitsShaders)
    }

    @Test func circuitBreakerStateMachine() {
        var breaker = GPUCircuitBreaker(frameBudgetSeconds: 0.008, tripConsecutiveOverruns: 3, cooldownFrames: 4)
        #expect(!breaker.isTripped)
        let initialAttempt = breaker.shouldAttemptFrame()
        #expect(initialAttempt)

        breaker.recordCommitDuration(0.012)
        breaker.recordCommitDuration(0.010)
        #expect(!breaker.isTripped)

        breaker.recordCommitDuration(0.009)
        let overrunsOK = breaker.totalOverruns == 3
        #expect(breaker.isTripped)
        #expect(overrunsOK)

        let skipped = (0..<4).map { _ in breaker.shouldAttemptFrame() }
        let skipsMatch = skipped == [false, false, false, false]
        let isHalfOpen = breaker.phase == .halfOpen
        #expect(skipsMatch)
        #expect(isHalfOpen)
        let probeAttempt = breaker.shouldAttemptFrame()
        #expect(probeAttempt)

        breaker.recordCommitDuration(0.002)
        let recovered = !breaker.isTripped && breaker.phase == .closed && breaker.consecutiveOverruns == 0
        #expect(recovered)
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
