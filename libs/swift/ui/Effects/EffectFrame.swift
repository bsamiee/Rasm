public import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectFrame: Equatable, Sendable {
    public var bounds: CGRect
    public var context: EffectContext = .idle
    public var budget: EffectBudget = .full
    public var canvas: CGRect? = nil
}

@MemberwiseInit(.public) public struct EffectTextures: Sendable {
    public var source: (any MTLTexture)? = nil
    public var picture: (any MTLTexture)? = nil
    public var mask: Coverage.Raster? = nil
    public var destination: any MTLTexture
    public var session: ComputeEffectSession
    @Init(.ignore) internal var limit: EffectLimit.Stated? = nil

    internal var unmasked: Self {
        var copy = self
        copy.mask = nil
        return copy
    }

    internal func limited(by limit: EffectLimit.Stated, into target: any MTLTexture) -> Self {
        var copy = unmasked
        (copy.limit, copy.destination) = (limit, target)
        return copy
    }
}

@MemberwiseInit(.public) public struct EffectShare: Sendable {
    public var value: Double = 1
    public var picture: (any MTLTexture)? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectFrame {
    public init(size: CGSize, context: EffectContext = .idle, budget: EffectBudget = .full) { self.init(bounds: CGRect(origin: .zero, size: size), context: context, budget: budget) }

    public init(covering texture: any MTLTexture, layer: CGRect? = nil, context: EffectContext = .idle, budget: EffectBudget = .full) {
        let whole = CGRect(origin: .zero, size: context.size(of: texture))
        self.init(bounds: layer ?? whole, context: context, budget: budget, canvas: whole)
    }

    public func points(_ length: EffectLength) -> Double {
        let points = length.points + length.share * Double(min(bounds.width, bounds.height))
        return points.isFinite ? points : 0
    }

    public func reads(passes: Int = 1) -> Int {
        let pixels = Double(max(1, bounds.width * bounds.height / (context.pixelLength * context.pixelLength)))
        let share = Double(budget.readsPerFrame) / (pixels * Double(max(1, passes)))
        let range = EffectBudget.readsPerPixel
        return Int(min(max(share, Double(range.lowerBound)), Double(range.upperBound)))
    }

    internal var margin: SIMD4<Float> {
        let whole = canvas ?? bounds
        let sides = SIMD4(Float(bounds.minX - whole.minX), Float(bounds.minY - whole.minY), Float(whole.maxX - bounds.maxX), Float(whole.maxY - bounds.maxY))
        return pointwiseMax(sides, .zero)
    }

    internal func with(context: EffectContext) -> Self {
        var copy = self
        copy.context = context
        return copy
    }

    public func at(_ time: Double) -> Self { with(context: context.withTime(time)) }
}

extension EffectTextures {
    internal var image: FieldPicture? { picture.map { picture in .texture(picture) } }

    internal func given() throws(RenderingError) -> (any MTLTexture)? {
        try RenderingError.require(mask == nil, .parameters)
        return source
    }

    internal func content() throws(RenderingError) -> any MTLTexture {
        switch try given() {
        case let source?: source
        case nil: throw .unmet(.requiredInput)
        }
    }
}
