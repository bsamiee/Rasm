internal import CustomDump
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceCapabilitiesAndTimingTests {
    @Test func downgradesCapabilitiesAndReportsExactFallbacks() {
        let sdrDisplay = SurfaceDisplayMetrics(
            maximumFramesPerSecond: 60, minimumRefreshInterval: 1.0 / 60.0, maximumRefreshInterval: 1.0 / 60.0, updateGranularity: 1.0 / 60.0, potentialEDRHeadroom: 1.0, referenceEDRHeadroom: 0,
            backingScaleFactor: 2.0)
        let capabilities = SurfaceCapabilities(
            supportsMetal4: false, supportsResidencySets: false, supports32BitFloatFiltering: false, supportsRaytracing: false, hasUnifiedMemory: true, recommendedMaxWorkingSetSize: 1 << 30,
            maximumConcurrentCompilationTaskCount: 4, maxThreadsPerThreadgroup: SIMD3(1024, 1024, 64), display: sdrDisplay)
        let requestedPixels = PixelContract(drawablePixelFormat: .rgba32Float, colorSpace: .extendedLinearDisplayP3, dynamicRange: .edr(headroom: 3.0))
        let configuration = MetalSurfaceConfiguration(pixels: requestedPixels, preferredFrameRateRange: CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120))

        let resolvedPixels = capabilities.resolvedPixels(for: requestedPixels)
        expectNoDifference(resolvedPixels.drawablePixelFormat, .rgba16Float)
        expectNoDifference(resolvedPixels.dynamicRange, .sdr)
        expectNoDifference(capabilities.resolvedPixels(for: .edr, isOpaque: true), PixelContract(drawablePixelFormat: .bgr10a2Unorm, colorSpace: .displayP3, dynamicRange: .sdr))
        expectNoDifference(capabilities.resolvedPixels(for: .edr).drawablePixelFormat, .rgba16Float)
        expectNoDifference(capabilities.preferredDynamicRange(for: requestedPixels, preference: nil, budget: .full), .standard)
        expectNoDifference(capabilities.resolvedHeadroom(for: requestedPixels, dynamicRange: .standard), 1.0)

        let range = capabilities.resolvedFrameRateRange(for: configuration, renderActivity: .active, budget: .full)
        expectNoDifference(range.maximum, 60)
        expectNoDifference(range.preferred, 60)
        expectNoDifference(range.minimum, 30)

        expectNoDifference(
            capabilities.fallbacks(for: configuration), [.metal4Unavailable, .standardDynamicRange, .reducedPrecisionIntermediate, .perSubmissionResidency, .clampedFrameRate(maximumHz: 60)])
    }

    @Test func resolvesDynamicRangeAndHeadroomAcrossFocusAndBudget() {
        let proMotionEDR = SurfaceDisplayMetrics(
            maximumFramesPerSecond: 120, minimumRefreshInterval: 1.0 / 120.0, maximumRefreshInterval: 1.0 / 24.0, updateGranularity: 0, potentialEDRHeadroom: 4.0, referenceEDRHeadroom: 2.0,
            backingScaleFactor: 2.0)
        let capabilities = SurfaceCapabilities(
            supportsMetal4: true, supportsResidencySets: true, supports32BitFloatFiltering: true, supportsRaytracing: true, hasUnifiedMemory: true, recommendedMaxWorkingSetSize: 8 << 30,
            maximumConcurrentCompilationTaskCount: 8, maxThreadsPerThreadgroup: SIMD3(1024, 1024, 64), display: proMotionEDR)
        let requested = PixelContract(dynamicRange: .edr(headroom: 6.0))

        expectNoDifference(proMotionEDR.supportsVariableRefreshRate, true)
        expectNoDifference(proMotionEDR.supportsExtendedDynamicRange, true)
        expectNoDifference(capabilities.resolvedPixels(for: requested).dynamicRange, .edr(headroom: 4.0))
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: nil, budget: .full, isFocused: true), .high)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: nil, budget: .full, isFocused: false), .constrainedHigh)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: nil, budget: .balanced, isFocused: true), .constrainedHigh)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: .automatic, budget: .balanced, isFocused: false), .automatic)
        expectNoDifference(capabilities.preferredDynamicRange(for: requested, preference: .high, budget: .minimal, isFocused: true), .standard)
        expectNoDifference(capabilities.resolvedHeadroom(for: requested, dynamicRange: .high), 4.0)
        expectNoDifference(capabilities.resolvedHeadroom(for: requested, dynamicRange: .standard), 1.0)
        let precise = PixelContract(drawablePixelFormat: .rgba32Float, colorSpace: .extendedLinearDisplayP3, dynamicRange: .edr(headroom: 2))
        expectNoDifference(capabilities.resolvedPixels(for: precise).drawablePixelFormat, .rgba16Float)
        expectNoDifference(capabilities.fallbacks(for: MetalSurfaceConfiguration(pixels: precise)), [.reducedPrecisionIntermediate])
        expectNoDifference(capabilities.fallbacks(for: MetalSurfaceConfiguration(pixels: requested, preferredFrameRateRange: CAFrameRateRange(minimum: 0, maximum: 120))), [])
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

    @Test func surfaceRenderClockClampsHitchesAndToleratesBeatJitter() {
        let configuration = MetalSurfaceConfiguration(minimumPresentationInterval: 1.0 / 30.0, maximumFrameDelta: 0.1)
        let interval = 1.0 / 30.0
        let first = SurfaceRenderClock().advancing(presentation: 1.0, deadline: 0.992, context: .idle, configuration: configuration, budget: .full, nominalInterval: interval)
        #expect(!first.clock.admits(presentation: 1.016, configuration: configuration))
        #expect(first.clock.admits(presentation: 1.0 + interval - 0.0003, configuration: configuration))

        let afterHitch = first.clock.advancing(presentation: 1.6, deadline: 1.592, context: .idle, configuration: configuration, budget: .full, nominalInterval: interval)
        expectNoDifference(afterHitch.context.frameTiming?.elapsed, 0.1)
        let hitchTimingError = abs(afterHitch.context.time - 0.1)
        #expect(hitchTimingError < 1e-9)

        let resumed = afterHitch.clock.paused.advancing(presentation: 5.0, deadline: 4.992, context: .idle, configuration: configuration, budget: .full)
        expectNoDifference(resumed.context.frameTiming?.elapsed, 0)
        let resumedTimingError = abs(resumed.context.time - 0.1)
        #expect(resumedTimingError < 1e-9)
    }
}
