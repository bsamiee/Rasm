public import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import MetalFX
@unsafe @preconcurrency public import QuartzCore
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MetalSurfaceConfiguration: Equatable, Sendable {
    public enum DrawableAccess: Equatable, Hashable, Sendable {
        case renderAttachment
        case shaderReadWrite
    }

    public enum EmptyFrame: Equatable, Hashable, Sendable {
        case skip
        case clear
    }

    public enum FrameLatency: Float, Hashable, Sendable {
        case oneFrame = 1
        case twoFrames = 2
    }

    public enum Upscaling: Equatable, Hashable, Sendable {
        case compositor
        case spatial
    }

    public enum ToneMapping: Equatable, Hashable, Sendable {
        case off
        case hdr10(luminance: ClosedRange<Float>, reference: Float = 100)
        case hlg

        var metadata: CAEDRMetadata? {
            switch self {
            case .off: nil
            case .hdr10(let luminance, let reference): .hdr10(minLuminance: luminance.lowerBound, maxLuminance: luminance.upperBound, opticalOutputScale: reference)
            case .hlg: .hlg
            }
        }
    }

    public var label: String = "Effects.MetalSurface"
    public var pixels: PixelContract = .edr
    public var preferredFrameRateRange: CAFrameRateRange = .default
    public var minimumPresentationInterval: TimeInterval = 0
    public var presentsWithTransaction: Bool = false
    public var ringDepth: RingDepth = .triple
    public var pacing: FramePacing.Limits = .init()
    public var drawableAccess: DrawableAccess = .renderAttachment
    public var frameLatency: FrameLatency? = nil
    public var maximumFrameDelta: TimeInterval? = 0.1
    public var dynamicRangePreference: SurfaceDynamicRange? = nil
    public var contentsGravity: CALayerContentsGravity = .resize
    public var emptyFrame: EmptyFrame = .skip
    public var hiddenRetention: Duration? = .seconds(10)
    public var minimumResolution: Double = 0.5
    public var upscaling: Upscaling = .compositor
    public var isOpaque: Bool = false
    public var toneMapping: ToneMapping = .off

    var attachmentColorSpace: PixelColorSpace { pixels.drawableColorSpace.stored(in: pixels.drawablePixelFormat) }

    func resolvedFrameLatency(for cadence: EffectPass.Cadence) -> FrameLatency { frameLatency ?? (cadence == .display && !presentsWithTransaction ? .twoFrames : .oneFrame) }

    func resolution(for cadence: EffectPass.Cadence, budget: EffectBudget) -> Double {
        cadence == .display && contentsGravity == .resize ? min(1, max(.ulpOfOne, minimumResolution, budget.sampleScale)) : 1
    }

    func resolvedFrameRateRange(renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        let range = preferredFrameRateRange
        let activityLimit = renderActivity.merged(with: budget.activity).effectiveHz.map { Float($0) }
        let limits = [activityLimit, range.maximum, Float(1 / minimumPresentationInterval)].compactMap(\.self).filter { $0.isFinite && $0 > 0 }
        return limits.min().map { maximum in
            let minimum = min(range.minimum, maximum)
            let preferred = range.preferred.map { min(max($0, minimum), maximum) } ?? maximum
            return CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: preferred)
        } ?? range
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PixelContract { var upscaling: MTLFXSpatialScalerColorProcessingMode { dynamicRange.isExtended ? .hdr : drawableColorSpace == drawableColorSpace.linear ? .linear : .perceptual } }
