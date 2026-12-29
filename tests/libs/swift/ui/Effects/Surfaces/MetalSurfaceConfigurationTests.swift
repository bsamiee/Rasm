internal import CustomDump
internal import Interface
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct MetalSurfaceConfigurationTests {
    @Test(arguments: [(24, Float(24)), (120, 60)]) func aThrottledBudgetCapsTheRateOfASurface(_ requested: Int, _ expected: Float) {
        let budget = EffectBudget.resolve(activity: .throttled(hz: requested))
        let surface = MetalSurfaceConfiguration(preferredFrameRateRange: CAFrameRateRange(minimum: 90, maximum: 120, preferred: 120))
        let cadence = surface.resolvedFrameRateRange(renderActivity: .active, budget: budget)
        expectNoDifference(cadence.minimum, expected)
        expectNoDifference(cadence.maximum, expected)
        expectNoDifference(cadence.preferred, expected)
    }

    @Test(arguments: [(.display, false, 2), (.display, true, 1), (.demand, false, 1)] as [(EffectPass.Cadence, Bool, Float)]) func asksTheDisplayForALatencyItAccepts(
        _ cadence: EffectPass.Cadence, _ transactional: Bool, _ frames: Float
    ) {
        let configuration = MetalSurfaceConfiguration(presentsWithTransaction: transactional, ringDepth: .triple)
        expectNoDifference(configuration.resolvedFrameLatency(for: cadence).rawValue, frames)
    }

    @Test(
        arguments: [(.display, .balanced, .resize, 0.75), (.display, .balanced, .center, 1), (.demand, .balanced, .resize, 1), (.display, EffectBudget(sampleScale: 0.1), .resize, 0.5)]
            as [(EffectPass.Cadence, EffectBudget, CALayerContentsGravity, Double)]) func onlyAMovingSurfaceThatCoreAnimationScalesDrawsFewerPixels(
            _ cadence: EffectPass.Cadence, _ budget: EffectBudget, _ gravity: CALayerContentsGravity, _ share: Double
        )
    { expectNoDifference(MetalSurfaceConfiguration(contentsGravity: gravity).resolution(for: cadence, budget: budget), share) }
}
