public import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectFrame: Equatable, Sendable {
    public var bounds: CGRect
    public var context: EffectContext = .idle
    public var budget: EffectBudget = .full
}

@MemberwiseInit(.public) public struct EffectTextures: Sendable {
    public var source: (any MTLTexture)? = nil
    public var picture: (any MTLTexture)? = nil
    public var mask: Coverage.Raster? = nil
    public var destination: any MTLTexture
    public var session: ComputeEffectSession
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectFrame {
    public init(size: CGSize, context: EffectContext = .idle, budget: EffectBudget = .full) { self.init(bounds: CGRect(origin: .zero, size: size), context: context, budget: budget) }

    public init(covering texture: any MTLTexture, context: EffectContext = .idle, budget: EffectBudget = .full) { self.init(size: context.size(of: texture), context: context, budget: budget) }

    internal func with(context: EffectContext) -> Self { Self(bounds: bounds, context: context, budget: budget) }
}

extension EffectTextures {
    internal func content() throws(RenderingError) -> any MTLTexture {
        switch source {
        case let source?: source
        case nil: throw .unmet(.requiredInput)
        }
    }
}
