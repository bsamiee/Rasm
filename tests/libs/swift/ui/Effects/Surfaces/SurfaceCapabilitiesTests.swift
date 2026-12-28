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
    @Test func aSurfaceIsShownAsItsDeviceAndDisplayAllowAndSaysWhatItGaveUp() {
        let capabilities = SurfaceCapabilities(supportsMetal4: false)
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
            capabilities.fallbacks(for: configuration), [.metal4Unavailable, .standardDynamicRange, .reducedPrecisionIntermediate, .clampedFrameRate(maximumHz: 60)])
    }

    @Test func aDisplayThatShowsAllThatIsAskedReportsNoFallback() {
        let asked = MetalSurfaceConfiguration(pixels: PixelContract(dynamicRange: .edr(headroom: 2)), preferredFrameRateRange: CAFrameRateRange(minimum: 0, maximum: 120))
        expectNoDifference(SurfaceCapabilities(maximumFramesPerSecond: 120, potentialHeadroom: 4).fallbacks(for: asked), [])
    }

    @Test(arguments: [(6, 1, 1), (2, 4, 2), (6, 4, 4)] as [(Float, Float, Float)]) func aPictureIsShownNoBrighterThanItAsksOrItsDisplayAllows(asked: Float, allowed: Float, shown: Float) {
        let pixels = PixelContract(dynamicRange: .edr(headroom: asked))
        let capabilities = SurfaceCapabilities(potentialHeadroom: allowed)
        expectNoDifference(capabilities.resolvedPixels(for: pixels).dynamicRange.effectiveHeadroom, shown)
        expectNoDifference(capabilities.resolvedHeadroom(for: pixels, dynamicRange: .high), CGFloat(shown))
        expectNoDifference(capabilities.resolvedHeadroom(for: pixels, dynamicRange: .standard), 1)
    }

    @Test(
        arguments: [
            (nil, .full, true, .high), (nil, .full, false, .constrainedHigh), (nil, .balanced, true, .constrainedHigh), (.automatic, .balanced, false, .automatic), (.high, .minimal, true, .standard)
        ] as [(CALayer.DynamicRange?, EffectBudget, Bool, CALayer.DynamicRange)]) func aSurfaceTakesItsWholeRangeInFocusAtFullQualityOrWhenAskedTo(
            preference: CALayer.DynamicRange?, budget: EffectBudget, isFocused: Bool, range: CALayer.DynamicRange
        )
    {
        let pixels = PixelContract(dynamicRange: .edr(headroom: 2))
        expectNoDifference(SurfaceCapabilities(potentialHeadroom: 4).preferredDynamicRange(for: pixels, preference: preference, budget: budget, isFocused: isFocused), range)
    }
}
