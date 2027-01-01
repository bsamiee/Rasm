public import Containers
internal import EffectsLayout
internal import Encoding
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct EffectLimit: Editable, Equatable, Sendable {
    public var mix: Varying = 1
    public var blend: shading_blend_mode = .normal
    public var space: BlendingSpace = .display()
    public var keepsReach: Bool = false

    var isWhole: Bool { mix == 1 && blend == .normal }
    var scalesReach: Bool { !keepsReach && blend == .normal && mix.control == nil }

    func within(_ outer: Self?) -> Self {
        outer.map { outer in Self(mix: mix.times(outer.mix), blend: blend == .normal ? outer.blend : blend, space: blend == .normal ? outer.space : space, keepsReach: keepsReach || outer.keepsReach) }
            ?? self
    }
}

@MemberwiseInit(.public) public struct EffectShare: Sendable {
    public var value: Double = 1
    public var picture: (any MTLTexture)? = nil
}

public struct Limited<Base: Effect>: EffectGroup {
    public var base: Base
    public var limit: EffectLimit
    var name: String?

    public var drivers: EffectDriver { isShown ? base.drivers.union(limit.mix.drivers) : [] }
    public var authoredColors: [EffectColor] { base.authoredColors + limit.mix.authoredColors }
    public var parts: [any Effect] { [base] }
    public var withoutFlashes: Self { with { limited in limited.base = base.withoutFlashes } }
    public var withoutTransparency: Self { with { limited in limited.base = base.withoutTransparency } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        isShown ? base.refusals(in: frame) + effect_placement.refusals(of: limit.mix.value, at: \.mix) + (limit.mix.follows?.field.refusals ?? []) : []
    }
}

extension Limited: Equatable where Base: Equatable {}
extension Limited: WrappedEffect { var layer: EffectLayer { .limit(limit) } }

extension Limited: SurfaceEffect where Base: SurfaceEffect {
    public var resolvesOverTime: Bool { isShown && base.resolvesOverTime }
    public func passes(in frame: EffectFrame) -> [EffectPass] { isShown ? base.passes(in: frame).limited(by: limit) : [] }
}

extension Limited: FiniteSurfaceEffect where Base: SurfaceEffect {
    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { isShown ? (limit.mix.drivers.contains(.clock) ? nil : base.windows(in: frame)) : [] }
}

extension Limited: InlineSurfaceEffect where Base: InlineSurfaceEffect {
    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        switch base {
        case _ where !isShown: .disabled
        case let drawn as any DrawnEffect: drawn.draw(in: frame).limited(by: limit).inline(in: frame)
        case _: limit.isWhole ? base.inlinePass(in: frame) : .unsupported(.dependentLimit)
        }
    }
}

extension Limited: DrawnEffect where Base: DrawnEffect {
    public func draw(in frame: EffectFrame) -> EffectDraw { isShown ? base.draw(in: frame).limited(by: limit) : .unchanged }

    public func draws(in frame: EffectFrame) -> [EffectDraw] { isShown ? base.draws(in: frame).map { draw in draw.limited(by: limit) } : [] }
}

extension Limited: ComputeEffect where Base: ComputeEffect {
    public var appliesLimit: Bool { base.appliesLimit }

    public func sourceTime(at time: Double) -> Double { isShown ? base.sourceTime(at: time) : time }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        try isShown ? base.reach(in: frame.sharing(limit.mix, taken: base.appliesLimit && !limit.keepsReach)) + maskReach(in: frame) : .zero
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let limited = textures.with { held in held.limit = limit.within(textures.limit) }
        switch (isShown, textures.source) {
        case (false, let source?): try graph.transferEffect(source, into: textures.destination, context: frame.context)
        case (false, nil): try graph.clearEffect(textures.destination)
        case (true, _) where base.appliesLimit: try graph.looped(base, limited, in: frame)
        case (true, _): try limited.mixed(in: frame, into: &graph) { textures, frame, graph throws(RenderingError) in try graph.looped(base, textures, in: frame) }
        }
    }

    private func maskReach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try EffectDraw.unchanged.limited(by: limit).reach(in: frame) }
}

extension Limited: SweptEffect where Base: ComputeEffect {
    func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] {
        let shared = frame.sharing(limit.mix, taken: base.appliesLimit && !limit.keepsReach)
        let own = try isShown ? base.swept(in: shared) : []
        let mask = try own.isEmpty ? PictureWindows.Reach.zero : maskReach(in: frame)
        return own.map { sweep in
            EffectSweep(reach: mask + sweep.reach) { textures, frame, window, graph throws(RenderingError) in
                try sweep.encode(textures.with { held in held.limit = base.appliesLimit ? limit.within(textures.limit) : nil }, frame, window, &graph)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Effect {
    public func limited(
        to mask: Following? = nil, least: Double = 0, mix: Double = 1, blend: shading_blend_mode = .normal, space: BlendingSpace = .display(), keepsReach: Bool = false
    ) -> Limited<Self> { Limited(base: self, limit: EffectLimit(mix: Varying(mix, follows: mask, least: least), blend: blend, space: space, keepsReach: keepsReach)) }

    func limited(by limit: EffectLimit, named name: String?) -> any Effect { Limited(base: self, limit: limit, name: name) }
}

extension [EffectPass] {
    fileprivate func limited(by limit: EffectLimit) -> Self {
        let isMixable = limit.isWhole || count(where: \.isInline) == 1
        return map { pass in
            switch pass {
            case .surface(let placement, let configuration, let cadence, let pipelines, let own, let encode):
                .surface(placement, configuration: configuration, cadence: cadence, pipelines: pipelines, within: own?.within(limit) ?? limit, encode: encode)
            case .draws(let draws) where isMixable: .draws(draws.map { draw in draw.limited(by: limit) })
            case .inline where limit.isWhole: pass
            case .draws, .inline: .inline { _ in .unsupported(.dependentLimit) }
            }
        }
    }
}

extension EffectTextures {
    public func share(of number: Varying = 1, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> EffectShare {
        let whole = limit.map { limit in number.times(limit.mix) } ?? number
        let drawn = try whole.follows.map { mask throws(RenderingError) in try graph.picture(of: mask, over: self, in: frame) }
        return EffectShare(value: whole.value, picture: drawn)
    }

    public func drawing(
        share number: Varying = 1, in frame: EffectFrame, into graph: inout PassGraph, _ draw: (EffectShare, Self, EffectFrame, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        switch limit {
        case let limit? where limit.keepsReach || limit.blend != .normal:
            let settled = try limit.keepsReach ? (limit: limit, share: number) : settledCoverage(of: limit, sharing: number, in: frame, into: &graph)
            try with { held in held.limit = settled.limit }.mixed(in: frame, into: &graph) { textures, frame, graph throws(RenderingError) in
                let share = try textures.share(of: settled.share, in: frame, into: &graph)
                try draw(share, textures, frame.sharing(share), &graph)
            }
        case .some, nil:
            let share = try share(of: number, in: frame, into: &graph)
            try draw(share, with { held in held.limit = nil }, frame.sharing(share), &graph)
        }
    }

    func mixed(in frame: EffectFrame, into graph: inout PassGraph, _ draw: (Self, EffectFrame, inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
        switch limit {
        case nil: try draw(self, frame, &graph)
        case let limit? where limit.isWhole: try draw(with { held in held.limit = nil }, frame, &graph)
        case .some:
            let original = try content()
            let form = frame.context.destination.stored(in: original.pixelFormat)
            let altered = try graph.effectTexture(
                like: destination, format: destination.pixelFormat.working(on: destination.device), label: "Effects.Limited", usage: [.shaderRead, .shaderWrite, .renderTarget])
            try draw(with { held in (held.destination, held.limit) = (altered, nil) }, frame.with { working in working.context.destination = form }, &graph)
            try EffectDraw(effect_image(encoding: form.displayEncoding, margin: frame.margin), picture: .texture(altered)).encode(self, in: frame, into: &graph)
        }
    }

    private func settledCoverage(of limit: EffectLimit, sharing number: Varying, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (limit: EffectLimit, share: Varying) {
        let mask = try limit.mix.control.map { mask throws(RenderingError) in
            Following(frame.laid(try graph.picture(of: mask, over: self, in: frame)).combined(.least, with: .value(1)).combined(.greatest, with: .value(0)))
        }
        let covered = mask.map { mask in Varying(1, follows: Following(mask.field.combined(.quotient, with: mask.field))) } ?? 1
        return (limit: limit.with { limit in limit.mix = covered }, share: number.times(Varying(mask == nil ? min(max(limit.mix.value, 0), 1) : 1, follows: mask)))
    }
}
