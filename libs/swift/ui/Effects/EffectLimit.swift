internal import EffectsLayout
internal import Encoding
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct EffectLimit: Equatable, Sendable {
    public var mix: Varying = 1
    public var blend: Blending_mode_code = .blending_mode_code_normal
    public var space: BlendingSpace = .display()
    public var keepsReach: Bool = false
}

public struct Limited<Base: Effect>: Effect {
    public var base: Base
    public var limit: EffectLimit

    public var drivers: EffectDriver { base.drivers.union(limit.mix.drivers) }
    public var authoredColors: [EffectColor] { base.authoredColors }
    public var degradesOnReduceTransparency: Bool { base.degradesOnReduceTransparency }
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, limit: limit) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, limit: limit) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        base.refusals(in: frame) + [effect_placement.parameter(\.mix)?.refusal(of: limit.mix.value)].compactMap(\.self) + (limit.mix.follows?.field.refusals ?? [])
    }
}

@MemberwiseInit(.public) public struct EffectShare: Sendable {
    public var value: Double = 1
    public var picture: (any MTLTexture)? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Effect {
    public func limited(
        to mask: Following? = nil, least: Double = 0, mix: Double = 1, blend: Blending_mode_code = .blending_mode_code_normal, space: BlendingSpace = .display(), keepsReach: Bool = false
    ) -> Limited<Self> { Limited(base: self, limit: EffectLimit(mix: Varying(mix, follows: mask, least: least), blend: blend, space: space, keepsReach: keepsReach)) }
}

extension Limited: WrappedEffect { internal var layer: EffectLayer { .limit(limit) } }

extension EffectLimit {
    internal func within(_ outer: Self?) -> Self {
        switch outer {
        case nil: self
        case let outer?:
            Self(
                mix: mix.times(outer.mix), blend: blend == .blending_mode_code_normal ? outer.blend : blend, space: blend == .blending_mode_code_normal ? outer.space : space,
                keepsReach: keepsReach || outer.keepsReach)
        }
    }
}

// --- [VIEWS]

extension Limited: Equatable where Base: Equatable {}

extension Limited: SurfaceEffect, InlineSurfaceEffect, DrawnEffect where Base: DrawnEffect {
    public var resolvesOverTime: Bool { base.resolvesOverTime }

    public func draw(in frame: EffectFrame) -> EffectDraw { base.draw(in: frame).limited(by: limit) }

    public func draws(in frame: EffectFrame) -> [EffectDraw] { limit.mix.follows?.field.readsContent == true ? [draw(in: frame)] : base.draws(in: frame).map { draw in draw.limited(by: limit) } }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let surfaces = base.passes(context: context, budget: budget).compactMap { pass in pass.limited(by: limit) }
        return surfaces.isEmpty ? inlinePasses(context: context, budget: budget) : surfaces
    }
}

extension Limited: FiniteSurfaceEffect where Base: DrawnEffect {
    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { limit.mix.isMoving ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}

extension EffectPass {
    fileprivate func limited(by limit: EffectLimit) -> Self? {
        switch self {
        case .inline: nil
        case .surface(let placement, let configuration, let cadence, let pipelines, let own, let encode):
            .surface(placement, configuration: configuration, cadence: cadence, pipelines: pipelines, within: own?.within(limit) ?? limit, encode: encode)
        }
    }
}

// --- [TEXTURES]

extension Limited: ComputeEffect where Base: ComputeEffect {
    public var appliesLimit: Bool { base.appliesLimit }

    public func sourceTime(at time: Double) -> Double { base.sourceTime(at: time) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let limit = limit.within(textures.limit)
        let reads = [source, textures.picture].compactMap(\.self)
        try textures.destination.requireExtent(of: [source])
        try RenderingError.require(([textures.destination] + reads).allSatisfy { $0.device === textures.session.device } && textures.session.device === graph.commandQueue.device, .sameDevice)
        func rendered() throws(RenderingError) -> any MTLTexture {
            let overlaps = reads.contains { StorageIdentity.overlaps($0, textures.destination) }
            var limited = textures
            limited.limit = limit
            limited.destination = try overlaps ? graph.effectTexture(like: textures.destination, label: "Effects.Limited.Destination") : textures.destination
            let isLimiting = base.appliesLimit && !(limit.keepsReach && base is any RenderedEffect)
            try isLimiting
                ? graph.looped(base, limited, in: frame) : limited.mixed(in: frame, into: &graph) { textures, frame, graph throws(RenderingError) in try graph.looped(base, textures, in: frame) }
            return limited.destination
        }
        let result = try limit.mix.value == 0 ? source : rendered()
        try graph.transferEffect(result, into: textures.destination, context: frame.context)
    }
}

extension EffectTextures {
    public func share(of number: Varying = 1, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> EffectShare {
        let whole = limit.map { limit in number.times(limit.mix) } ?? number
        let drawn = try whole.follows.map { mask throws(RenderingError) in try graph.picture(of: mask, over: self, in: frame) }
        return EffectShare(value: whole.value, picture: drawn)
    }

    internal func settledLimit(in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> EffectLimit? {
        switch limit?.mix.follows {
        case let mask? where mask.field.readsContent:
            var settled = limit
            settled?.mix.follows = Following(frame.laid(try graph.picture(of: mask, over: self, in: frame)))
            return settled
        case .some, nil: return limit
        }
    }

    internal func mixed(in frame: EffectFrame, into graph: inout PassGraph, _ draw: (Self, EffectFrame, inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
        switch limit {
        case nil: try draw(self, frame, &graph)
        case let limit?:
            let source = try content()
            let (space, form) = (frame.context.destination, frame.context.destination.stored(in: source.pixelFormat))
            var altered = self
            altered.limit = nil
            altered.destination = try graph.effectTexture(like: destination, format: destination.pixelFormat.working, label: "Effects.Limited", usage: [.shaderRead, .shaderWrite, .renderTarget])
            try draw(altered, frame.with { working in working.context.destination = form }, &graph)
            let isAlike = form == space.stored(in: destination.pixelFormat)
            let under = try isAlike ? source : graph.effectTexture(like: destination, label: "Effects.Limited.Source")
            try graph.transferEffect(source, into: under, context: frame.context)
            try EffectDraw(effect_image(encoding: form.displayEncoding, margin: frame.margin), picture: .texture(altered.destination)).encode(
                EffectTextures(source: under, picture: picture, destination: destination, session: session, limit: limit), in: frame, into: &graph)
        }
    }
}
