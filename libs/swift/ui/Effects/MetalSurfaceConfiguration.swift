public import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct MetalSurfaceConfiguration: Equatable, Sendable {
    public enum DrawableAccess: Equatable, Hashable, Sendable {
        case renderAttachment
        case shaderReadWrite
    }

    public enum Presentation: Equatable, Sendable {
        case immediate
        case afterMinimumDuration(TimeInterval)
        case onRequest(UUID?)

        var normalized: Self {
            switch self {
            case .afterMinimumDuration(let duration) where !duration.isFinite || duration <= 0: .immediate
            default: self
            }
        }

        var isOnRequest: Bool {
            switch self {
            case .onRequest: true
            case .immediate, .afterMinimumDuration: false
            }
        }
    }

    package enum EmptyFrame: Equatable, Sendable {
        case skip
        case clear
    }

    public var pixels: PixelContract
    public var preferredMinimumFrameRate: Float
    public var preferredMaximumFrameRate: Float
    public var preferredFrameRate: Float
    public var presentsWithTransaction: Bool
    public var ringDepth: RingDepth
    public var presentation: Presentation
    public var frameBudgetSeconds: TimeInterval
    public var drawableAccess: DrawableAccess
    public var preferredFrameLatency: Float?
    public var maximumFrameDelta: TimeInterval?
    public var dynamicRangePreference: SurfaceDynamicRange?
    public var executionPolicy: MetalSurfaceExecutionPolicy
    public var contentRevision: UInt64?
    package var contentsGravity: CALayerContentsGravity?
    package var emptyFrame: EmptyFrame = .skip

    public init(
        pixels: PixelContract = .edr, preferredMinimumFrameRate: Float = 0, preferredMaximumFrameRate: Float = 0, preferredFrameRate: Float = 0, presentsWithTransaction: Bool = false,
        ringDepth: RingDepth = .triple, presentation: Presentation = .immediate, frameBudgetSeconds: TimeInterval = 1.0 / 60.0, drawableAccess: DrawableAccess = .shaderReadWrite,
        preferredFrameLatency: Float? = nil, maximumFrameDelta: TimeInterval? = 0.1, dynamicRangePreference: SurfaceDynamicRange? = nil,
        executionPolicy: MetalSurfaceExecutionPolicy = .sharedRunLoop(), contentRevision: UInt64? = nil
    ) {
        self.pixels = pixels
        self.preferredMinimumFrameRate = preferredMinimumFrameRate
        self.preferredMaximumFrameRate = preferredMaximumFrameRate
        self.preferredFrameRate = preferredFrameRate
        self.presentsWithTransaction = presentsWithTransaction
        self.ringDepth = ringDepth
        self.presentation = presentation
        self.frameBudgetSeconds = frameBudgetSeconds
        self.drawableAccess = drawableAccess
        self.preferredFrameLatency = preferredFrameLatency
        self.maximumFrameDelta = maximumFrameDelta
        self.dynamicRangePreference = dynamicRangePreference
        self.executionPolicy = executionPolicy
        self.contentRevision = contentRevision
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }

    var frameRateRange: CAFrameRateRange {
        let ceiling = [preferredMaximumFrameRate, preferredFrameRate, preferredMinimumFrameRate].first { $0.isFinite && $0 > 0 }
        switch ceiling {
        case let maximum?:
            let minimum = preferredMinimumFrameRate.isFinite ? min(max(0, preferredMinimumFrameRate), maximum) : 0
            let preferred = preferredFrameRate.isFinite && preferredFrameRate > 0 ? min(max(minimum, preferredFrameRate), maximum) : nil
            return CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: preferred)
        case nil: return .default
        }
    }

    var attachmentColorSpace: PixelColorSpace { pixels.drawableColorSpace.stored(in: pixels.drawablePixelFormat) }

    func resolvedFrameRateRange(renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        let range = frameRateRange
        let limit = renderActivity.merged(with: budget.activity).effectiveHz.flatMap { $0 > 0 ? Float($0) : nil }
        let presentationLimit = Float(1 / minimumPresentationInterval)
        let cap = [limit, range.maximum > 0 ? range.maximum : nil, presentationLimit.isFinite ? presentationLimit : nil].compactMap(\.self).min()
        return cap.map { maximum in
            let minimum = min(range.minimum, maximum)
            let preferred = range.preferred.map { min(max($0, minimum), maximum) } ?? maximum
            return CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: preferred)
        } ?? .default
    }

    var minimumPresentationInterval: TimeInterval {
        switch presentation.normalized {
        case .afterMinimumDuration(let duration): duration
        case .immediate, .onRequest: 0
        }
    }
}
