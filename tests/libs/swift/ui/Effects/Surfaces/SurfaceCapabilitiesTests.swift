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

        expectNoDifference(capabilities.fallbacks(for: configuration), [.metal4Unavailable, .standardDynamicRange, .reducedPrecisionIntermediate, .clampedFrameRate(maximumHz: 60)])
    }

    @Test func aDisplayThatShowsAllThatIsAskedReportsNoFallback() {
        let asked = MetalSurfaceConfiguration(pixels: PixelContract(dynamicRange: .edr(headroom: 2)), preferredFrameRateRange: CAFrameRateRange(minimum: 0, maximum: 120))
        expectNoDifference(SurfaceCapabilities(maximumFramesPerSecond: 120, potentialHeadroom: 4).fallbacks(for: asked), [])
    }

    @Test(
        arguments: [(6, 1, nil, 0, true, 1), (2, 4, nil, 0, true, 2), (6, 4, nil, 0, true, 4), (6, 5, 4, 2, true, 2), (6, 5, 4, 2, false, 4), (6, 5, 2, 4, true, 2)]
            as [(Float, Float, Float?, Float, Bool, CGFloat)]) func aPictureFitsTheRequestedDisplayLimits(
            requested: Float, potential: Float, current: Float?, reference: Float, usesReference: Bool, shown: CGFloat
        )
    {
        let capabilities = SurfaceCapabilities(potentialHeadroom: potential, currentHeadroom: current, referenceHeadroom: reference)
        let pixels = PixelContract(dynamicRange: .edr(headroom: requested))
        let settings = MetalSurfaceConfiguration(pixels: pixels, usesReferenceHeadroom: usesReference)
        let resolved = capabilities.resolved(settings, budget: .full, isFocused: true, enlarges: false)
        #expect(resolved.usesReferenceHeadroom == (usesReference && reference > 0))
        #expect(resolved.pixels.dynamicRange.effectiveHeadroom == min(requested, potential))
        #expect(capabilities.resolvedHeadroom(for: resolved.pixels, dynamicRange: .high, usesReferenceHeadroom: resolved.usesReferenceHeadroom) == shown)
        #expect(capabilities.resolvedHeadroom(for: resolved.pixels, dynamicRange: .standard) == 1)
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
