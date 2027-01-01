public import Containers
public import Foundation
public import Imaging
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import QuartzCore
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MetalSurfaceConfiguration: Editable, Equatable, Sendable {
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
    public var dynamicRangePreference: CALayer.DynamicRange? = nil
    public var contentsGravity: CALayerContentsGravity = .resize
    public var emptyFrame: EmptyFrame = .skip
    public var hiddenRetention: Duration? = .seconds(10)
    public var minimumResolution: Double = 0.5
    public var upscaling: Upscaling = .compositor
    public var isOpaque: Bool = false
    public var toneMapping: ToneMapping = .off
    public var usesReferenceHeadroom: Bool = true

    var attachmentColorSpace: PixelColorSpace { pixels.drawableColorSpace.stored(in: pixels.drawablePixelFormat) }

    func admits(_ presentation: TimeInterval, after last: TimeInterval?) -> Bool {
        let interval = minimumPresentationInterval.isFinite ? max(0, minimumPresentationInterval) : 0
        let tolerance = min(0.0005, interval * 0.05)
        return last.map { last in presentation - last + tolerance >= interval } ?? true
    }

    func resolvedFrameLatency(for cadence: EffectPass.Cadence, isPressed: Bool = false) -> FrameLatency {
        frameLatency ?? (cadence == .display && !presentsWithTransaction && !isPressed ? .twoFrames : .oneFrame)
    }

    func resolution(for cadence: EffectPass.Cadence, budget: EffectBudget, overrun: Double = 1) -> Double {
        let scale: Double =
            switch cadence {
            case .display: budget.sampleScale
            case .demand where budget.readsPerFrame != EffectBudget.export.readsPerFrame && overrun > 1: 1 / overrun.squareRoot()
            case .demand, .request: 1
            }
        return contentsGravity == .resize ? min(1, max(.ulpOfOne, minimumResolution.isFinite ? minimumResolution : 0, scale)) : 1
    }

    func resolvedFrameRateRange(renderActivity: RenderActivity, budget: EffectBudget, maximum: Int? = nil) -> CAFrameRateRange {
        let range = preferredFrameRateRange
        let activityLimit = renderActivity.merged(with: budget.activity).effectiveHz.map { Float($0) }
        let limits = [activityLimit, maximum.map { Float($0) }, range.maximum, Float(1 / minimumPresentationInterval)].lazy.compactMap(\.self).filter { $0.isFinite && $0 > 0 }
        return limits.min().map(range.limited(to:)) ?? range
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize {
    func surfacePixels(at scale: CGFloat) -> Self {
        let limit = 0..<CGFloat(UInt32.max)
        let width = (self.width * scale).rounded(.up)
        let height = (self.height * scale).rounded(.up)
        return limit.contains(width) && limit.contains(height) ? Self(width: width, height: height) : .zero
    }
}
