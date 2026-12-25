public import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct MetalSurfaceConfiguration: Equatable, Sendable {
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

    public var label: String
    public var pixels: PixelContract
    public var preferredFrameRateRange: CAFrameRateRange
    public var minimumPresentationInterval: TimeInterval
    public var presentsWithTransaction: Bool
    public var ringDepth: RingDepth
    public var pacing: FramePacing.Limits
    public var drawableAccess: DrawableAccess
    public var frameLatency: FrameLatency?
    public var maximumFrameDelta: TimeInterval?
    public var dynamicRangePreference: SurfaceDynamicRange?
    public var contentsGravity: CALayerContentsGravity
    public var emptyFrame: EmptyFrame
    public var hiddenRetention: Duration?

    public init(
        label: String = "Effects.MetalSurface", pixels: PixelContract = .edr, preferredFrameRateRange: CAFrameRateRange = .default, minimumPresentationInterval: TimeInterval = 0,
        presentsWithTransaction: Bool = false, ringDepth: RingDepth = .triple, pacing: FramePacing.Limits = .init(), drawableAccess: DrawableAccess = .shaderReadWrite,
        frameLatency: FrameLatency? = nil, maximumFrameDelta: TimeInterval? = 0.1, dynamicRangePreference: SurfaceDynamicRange? = nil, contentsGravity: CALayerContentsGravity = .resize,
        emptyFrame: EmptyFrame = .skip, hiddenRetention: Duration? = .seconds(10)
    ) {
        self.label = label
        self.pixels = pixels
        self.preferredFrameRateRange = preferredFrameRateRange
        self.minimumPresentationInterval = minimumPresentationInterval
        self.presentsWithTransaction = presentsWithTransaction
        self.ringDepth = ringDepth
        self.pacing = pacing
        self.drawableAccess = drawableAccess
        self.frameLatency = frameLatency
        self.maximumFrameDelta = maximumFrameDelta
        self.dynamicRangePreference = dynamicRangePreference
        self.contentsGravity = contentsGravity
        self.emptyFrame = emptyFrame
        self.hiddenRetention = hiddenRetention
    }

    var attachmentColorSpace: PixelColorSpace { pixels.drawableColorSpace.stored(in: pixels.drawablePixelFormat) }

    func resolvedFrameLatency(for cadence: EffectPass.Cadence) -> FrameLatency { frameLatency ?? (cadence == .display && !presentsWithTransaction ? .twoFrames : .oneFrame) }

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
