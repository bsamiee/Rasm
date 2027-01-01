public import AppKit
internal import Color
internal import Containers
public import Imaging
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceFallback: Equatable, Hashable, Sendable {
    case metal4Unavailable
    case standardDynamicRange
    case reducedPrecisionIntermediate
    case drawablePixels(PixelContract)
    case clampedFrameRate(maximumHz: Int)
}

public enum MetalSurfaceStatus: Equatable, Sendable {
    case idle
    case preparing
    case active(SurfaceCapabilities)
    case paused
    case faulted(RenderingError)
    case unavailable(RenderingError)

    public var error: RenderingError? {
        switch self {
        case .faulted(let error), .unavailable(let error): error
        case .idle, .preparing, .active, .paused: nil
        }
    }
}

@MemberwiseInit(.public) public struct SurfaceCapabilities: Hashable, Sendable {
    public var supportsMetal4: Bool = true
    public var maximumFramesPerSecond: Int = 60
    public var potentialHeadroom: Float = 1
    public var currentHeadroom: Float? = nil
    public var referenceHeadroom: Float = 0

    @MainActor public init(device: any MTLDevice, screen: NSScreen?) {
        self.init(
            supportsMetal4: device.supportsFamily(.metal4), maximumFramesPerSecond: max(1, screen?.maximumFramesPerSecond ?? 60),
            potentialHeadroom: Float(max(1, screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)),
            currentHeadroom: Float(max(1, screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)),
            referenceHeadroom: Float(max(0, screen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 0)))
    }

    public var supportsExtendedDynamicRange: Bool { potentialHeadroom > 1 }

    public func resolvedPixels(for requested: PixelContract, isOpaque: Bool = false, toneMapping: MetalSurfaceConfiguration.ToneMapping = .off) -> PixelContract {
        let extended = requested.dynamicRange.effectiveHeadroom > 1 && supportsExtendedDynamicRange
        let peak = extended ? min(requested.dynamicRange.effectiveHeadroom, potentialHeadroom) : 1
        let range: DynamicRangeMode = extended ? .edr(headroom: peak) : .sdr
        let space = requested.drawableColorSpace
        let format = requested.drawablePixelFormat
        let linear = space == space.linear || extended && toneMapping != .off
        let (storage, tag): (MTLPixelFormat, PixelColorSpace) =
            switch format {
            case .rgba16Float where requested.dynamicRange.isExtended && !extended && isOpaque && toneMapping == .off: (.bgr10a2Unorm, requested.prefersDisplayP3 ? .displayP3 : .sRGB)
            case .bgr10_xr, .bgr10_xr_srgb, .bgra10_xr, .bgra10_xr_srgb: format.layout.xrPixels(peak: peak, space: space, linear: linear, isOpaque: isOpaque)
            case .bgra8Unorm_srgb where !extended && linear: (.bgra8Unorm, space)
            case .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .bgr10a2Unorm: extended ? (.rgba16Float, space.linear) : (format, space)
            default: (.rgba16Float, extended ? space.linear : space)
            }
        return PixelContract(drawablePixelFormat: storage, colorSpace: tag, dynamicRange: range, isDeep: requested.isDeep)
    }

    public func preferredDynamicRange(for requested: PixelContract, preference: CALayer.DynamicRange?, budget: EffectBudget, isFocused: Bool = true) -> CALayer.DynamicRange {
        let extended = requested.dynamicRange.effectiveHeadroom > 1 && supportsExtendedDynamicRange && budget.permitsShaders
        return extended ? preference ?? (budget.sampleScale < 1 || !isFocused ? .constrainedHigh : .high) : .standard
    }

    public func resolvedHeadroom(for requested: PixelContract, dynamicRange: CALayer.DynamicRange, usesReferenceHeadroom: Bool = true) -> CGFloat {
        let display = min(potentialHeadroom, currentHeadroom ?? potentialHeadroom)
        let limit = usesReferenceHeadroom && referenceHeadroom > 0 ? min(display, referenceHeadroom) : display
        return dynamicRange == .standard ? 1 : CGFloat(max(1, min(requested.dynamicRange.effectiveHeadroom, limit)))
    }

    public func resolvedFrameRateRange(for configuration: MetalSurfaceConfiguration, renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget, maximum: maximumFramesPerSecond)
    }

    public func fallbacks(for configuration: MetalSurfaceConfiguration) -> [SurfaceFallback] {
        let requested = configuration.pixels
        let pixels = resolvedColor(configuration).pixels
        let standard = requested.dynamicRange.isExtended && !pixels.dynamicRange.isExtended
        let substitution: SurfaceFallback? =
            switch requested.drawablePixelFormat {
            case .rgba32Float: .reducedPrecisionIntermediate
            case .rgba16Float where standard && pixels.drawablePixelFormat == .bgr10a2Unorm: nil
            case let format: format == pixels.drawablePixelFormat && requested.drawableColorSpace == pixels.drawableColorSpace ? nil : .drawablePixels(pixels)
            }
        return [
            supportsMetal4 ? nil : SurfaceFallback.metal4Unavailable, standard ? .standardDynamicRange : nil, substitution,
            configuration.preferredFrameRateRange.maximum > Float(maximumFramesPerSecond) ? .clampedFrameRate(maximumHz: maximumFramesPerSecond) : nil
        ].compactMap(\.self)
    }

    func resolved(_ configuration: MetalSurfaceConfiguration, budget: EffectBudget, isFocused: Bool, enlarges: Bool) -> MetalSurfaceConfiguration {
        var shown = configuration
        shown.dynamicRangePreference = preferredDynamicRange(for: configuration.pixels, preference: configuration.dynamicRangePreference, budget: budget, isFocused: isFocused)
        shown.upscaling = enlarges ? configuration.upscaling : .compositor
        shown.drawableAccess = shown.upscaling == .spatial ? .shaderReadWrite : configuration.drawableAccess
        return resolvedColor(shown)
    }

    private func resolvedColor(_ configuration: MetalSurfaceConfiguration) -> MetalSurfaceConfiguration {
        configuration.with { shown in
            let standard = shown.dynamicRangePreference == .standard || !supportsExtendedDynamicRange || shown.pixels.dynamicRange.effectiveHeadroom <= 1
            shown.usesReferenceHeadroom = !standard && configuration.usesReferenceHeadroom && referenceHeadroom > 0
            shown.toneMapping = standard || shown.usesReferenceHeadroom || !CAEDRMetadata.isAvailable ? .off : configuration.toneMapping
            var display = self
            display.potentialHeadroom = standard ? 1 : potentialHeadroom
            shown.pixels = display.resolvedPixels(for: configuration.pixels, isOpaque: configuration.isOpaque, toneMapping: shown.toneMapping)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_pixel_layout {
    fileprivate func xrPixels(peak: Float, space: PixelColorSpace, linear: Bool, isOpaque: Bool) -> (MTLPixelFormat, PixelColorSpace) {
        let encoded = srgb && !linear && space.linear == .extendedLinearSRGB
        let ceiling = (1023.0 - 384) / 510
        let limit = encoded ? Gamut.sRGB.decode(SIMD3(repeating: ceiling)).x : ceiling
        let needsAlpha = !isOpaque || has_alpha
        return switch (Double(peak) <= limit, encoded) {
        case (false, _): (.rgba16Float, space.linear)
        case (true, true): (needsAlpha ? .bgra10_xr_srgb : .bgr10_xr_srgb, .extendedSRGB)
        case (true, false): (needsAlpha ? .bgra10_xr : .bgr10_xr, space.linear)
        }
    }
}
