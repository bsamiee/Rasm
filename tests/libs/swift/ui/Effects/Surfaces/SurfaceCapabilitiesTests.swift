internal import CustomDump
internal import Foundation
internal import Imaging
internal import Interface
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceCapabilitiesTests {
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

    @Test func aSurfaceIsShownAsItsDeviceAndDisplayAllowAndSaysWhatItGaveUp() {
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

    @Test func aDisplayThatShowsAllThatIsAskedReportsNoFallback() {
        let asked = MetalSurfaceConfiguration(pixels: PixelContract(dynamicRange: .edr(headroom: 2)), preferredFrameRateRange: CAFrameRateRange(minimum: 0, maximum: 120))
        expectNoDifference(Self.capable(of: 4).fallbacks(for: asked), [])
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
}
