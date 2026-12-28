internal import CustomDump
internal import Imaging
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

    private static func display(headroom: Float = 1, shortest: TimeInterval = 1.0 / 120, longest: TimeInterval = 1.0 / 24, granularity: TimeInterval = 0) -> SurfaceDisplayMetrics {
        SurfaceDisplayMetrics(
            maximumFramesPerSecond: 120, minimumRefreshInterval: shortest, maximumRefreshInterval: longest, updateGranularity: granularity, potentialEDRHeadroom: headroom, referenceEDRHeadroom: 0,
            backingScaleFactor: 2)
    }

    private static func capable(of headroom: Float) -> SurfaceCapabilities {
        SurfaceCapabilities(
            supportsMetal4: true, supportsResidencySets: true, supports32BitFloatFiltering: true, supportsRaytracing: true, hasUnifiedMemory: true, recommendedMaxWorkingSetSize: 8 << 30,
            maximumConcurrentCompilationTaskCount: 8, maxThreadsPerThreadgroup: SIMD3(1024, 1024, 64), display: display(headroom: headroom))
    }

    @Test(
        arguments: [(1.0 / 120, 1.0 / 24, 0, true), (1.0 / 120, 1.0 / 40, 1.0 / 240, true), (1.0 / 60, 1.0 / 60, 1.0 / 60, false), (1.0 / 60, 1.0 / 60, .nan, false)]
            as [(TimeInterval, TimeInterval, TimeInterval, Bool)]) func onlyADisplayWithTwoRefreshIntervalsVariesItsRate(
            shortest: TimeInterval, longest: TimeInterval, granularity: TimeInterval, varies: Bool
        )
    { expectNoDifference(Self.display(shortest: shortest, longest: longest, granularity: granularity).supportsVariableRefreshRate, varies) }

    @Test(arguments: [(6, 1, 1), (2, 4, 2), (6, 4, 4)] as [(Float, Float, Float)]) func aPictureIsShownNoBrighterThanItAsksOrItsDisplayAllows(asked: Float, allowed: Float, shown: Float) {
        let pixels = PixelContract(dynamicRange: .edr(headroom: asked))
        let capabilities = Self.capable(of: allowed)
        expectNoDifference(capabilities.resolvedPixels(for: pixels).dynamicRange.effectiveHeadroom, shown)
        expectNoDifference(capabilities.resolvedHeadroom(for: pixels, dynamicRange: .high), CGFloat(shown))
        expectNoDifference(capabilities.resolvedHeadroom(for: pixels, dynamicRange: .standard), 1)
    }

    @Test(
        arguments: [
            (nil, .full, true, .high), (nil, .full, false, .constrainedHigh), (nil, .balanced, true, .constrainedHigh), (.automatic, .balanced, false, .automatic), (.high, .minimal, true, .standard)
        ] as [(SurfaceDynamicRange?, EffectBudget, Bool, SurfaceDynamicRange)]) func aSurfaceTakesItsWholeRangeInFocusAtFullQualityOrWhenAskedTo(
            preference: SurfaceDynamicRange?, budget: EffectBudget, isFocused: Bool, range: SurfaceDynamicRange
        )
    {
        let pixels = PixelContract(dynamicRange: .edr(headroom: 2))
        expectNoDifference(Self.capable(of: 4).preferredDynamicRange(for: pixels, preference: preference, budget: budget, isFocused: isFocused), range)
    }

    @Test func aDisplayThatShowsAllThatIsAskedReportsNoFallback() {
        let asked = MetalSurfaceConfiguration(pixels: PixelContract(dynamicRange: .edr(headroom: 2)), preferredFrameRateRange: CAFrameRateRange(minimum: 0, maximum: 120))
        expectNoDifference(Self.capable(of: 4).fallbacks(for: asked), [])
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

    @Test(arguments: [(0.016, false), (0.032, false), (0.0332, true), (0.034, true)]) func aSurfaceWaitsForItsIntervalButForgivesJitter(elapsed: TimeInterval, admits: Bool) {
        let configuration = MetalSurfaceConfiguration(minimumPresentationInterval: 1.0 / 30)
        let (clock, _) = SurfaceRenderClock().advancing(presentation: 1, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        expectNoDifference(clock.admits(presentation: 1 + elapsed, configuration: configuration), admits)
    }

    @Test(arguments: [(0.05, 0.05), (0.1, 0.1), (0.6, 0.1)]) func aHitchMovesTimeByTheLongestStepAlone(gap: TimeInterval, step: TimeInterval) throws {
        let configuration = MetalSurfaceConfiguration(maximumFrameDelta: 0.1)
        let (clock, _) = SurfaceRenderClock().advancing(presentation: 1, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        let (_, context) = clock.advancing(presentation: 1 + gap, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        #expect(abs(context.time - step) < 1e-9)
        let timing = try #require(context.frameTiming)
        #expect(abs(timing.elapsed - step) < 1e-9)
    }

    @Test func timeStandsStillWhileASurfaceIsPaused() {
        let configuration = MetalSurfaceConfiguration(maximumFrameDelta: nil)
        func advanced(_ clock: SurfaceRenderClock, to presentation: TimeInterval) -> (clock: SurfaceRenderClock, context: EffectContext) {
            clock.advancing(presentation: presentation, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        }
        let shown = advanced(advanced(SurfaceRenderClock(), to: 1).clock, to: 1.25)
        let resumed = advanced(shown.clock.paused, to: 5)
        expectNoDifference([shown.context.time, resumed.context.time, advanced(resumed.clock, to: 5.5).context.time], [0.25, 0.25, 0.75])
    }
}
