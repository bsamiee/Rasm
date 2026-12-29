public import AppKit
internal import Containers
public import Imaging
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceFallback: Equatable, Hashable, Sendable {
    case metal4Unavailable
    case standardDynamicRange
    case reducedPrecisionIntermediate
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

    @MainActor public init(device: any MTLDevice, screen: NSScreen?) {
        self.init(
            supportsMetal4: device.supportsFamily(.metal4), maximumFramesPerSecond: max(1, screen?.maximumFramesPerSecond ?? 60),
            potentialHeadroom: Float(max(1, screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)))
    }

    public var supportsExtendedDynamicRange: Bool { potentialHeadroom > 1 }

    public func resolvedPixels(for requested: PixelContract, isOpaque: Bool = false) -> PixelContract {
        let range: DynamicRangeMode =
            switch (requested.dynamicRange, supportsExtendedDynamicRange) {
            case (.edr(let headroom), true): .edr(headroom: min(max(1.0, headroom), potentialHeadroom))
            case (.edr, false), (.sdr, _): .sdr
            }
        return switch (requested.drawablePixelFormat, requested.dynamicRange.isExtended && !range.isExtended && isOpaque) {
        case (.rgba16Float, true): PixelContract(dynamicRange: range, prefersDisplayP3: requested.prefersDisplayP3, isOpaque: isOpaque)
        case (.rgba32Float, _): PixelContract(drawablePixelFormat: .rgba16Float, colorSpace: requested.drawableColorSpace, dynamicRange: range)
        case (let format, _): PixelContract(drawablePixelFormat: format, colorSpace: requested.drawableColorSpace, dynamicRange: range)
        }
    }

    public func preferredDynamicRange(for requested: PixelContract, preference: CALayer.DynamicRange?, budget: EffectBudget, isFocused: Bool = true) -> CALayer.DynamicRange {
        switch (requested.dynamicRange.isExtended && supportsExtendedDynamicRange && budget.permitsShaders, preference) {
        case (false, _): .standard
        case (true, let explicit?): explicit
        case (true, nil): budget.sampleScale < 1.0 || !isFocused ? .constrainedHigh : .high
        }
    }

    public func resolvedHeadroom(for requested: PixelContract, dynamicRange: CALayer.DynamicRange) -> CGFloat {
        dynamicRange == .standard ? 1 : CGFloat(min(requested.dynamicRange.effectiveHeadroom, potentialHeadroom))
    }

    public func resolvedFrameRateRange(for configuration: MetalSurfaceConfiguration, renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget).limited(to: Float(maximumFramesPerSecond))
    }

    func resolved(_ configuration: MetalSurfaceConfiguration, budget: EffectBudget, isFocused: Bool, enlarges: Bool) -> MetalSurfaceConfiguration {
        configuration.with { shown in
            shown.pixels = resolvedPixels(for: configuration.pixels, isOpaque: configuration.isOpaque && configuration.toneMapping == .off)
            shown.dynamicRangePreference = preferredDynamicRange(for: configuration.pixels, preference: configuration.dynamicRangePreference, budget: budget, isFocused: isFocused)
            shown.upscaling = enlarges ? configuration.upscaling : .compositor
            shown.drawableAccess = shown.upscaling == .spatial ? .shaderReadWrite : configuration.drawableAccess
        }
    }

    public func fallbacks(for configuration: MetalSurfaceConfiguration) -> [SurfaceFallback] {
        [
            supportsMetal4 ? nil : SurfaceFallback.metal4Unavailable, configuration.pixels.dynamicRange.isExtended && !supportsExtendedDynamicRange ? .standardDynamicRange : nil,
            configuration.pixels.drawablePixelFormat == .rgba32Float ? .reducedPrecisionIntermediate : nil,
            configuration.preferredFrameRateRange.maximum > Float(maximumFramesPerSecond) ? .clampedFrameRate(maximumHz: maximumFramesPerSecond) : nil
        ].compactMap(\.self)
    }
}
