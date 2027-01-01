internal import Containers
internal import Encoding
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct DrivenEffect<Base: DrawnEffect>: DrawnEffect, EffectGroup {
    public let base: Base
    var name: String?
    let number: EffectNumber

    init(base: Base, number: EffectNumber) { (self.base, self.number) = (base, number) }

    public var drivers: EffectDriver { base.drivers.union(number.following.field.drivers) }
    public var authoredColors: [EffectColor] { base.authoredColors + number.following.authoredColors }
    public var parts: [any Effect] { [base] }
    public var withoutFlashes: Self { rebuilt(around: base.withoutFlashes) }
    public var withoutTransparency: Self { rebuilt(around: base.withoutTransparency) }

    public func draw(in frame: EffectFrame) -> EffectDraw { laid(in: frame)?.draw(in: frame) ?? [base.draw(in: frame)].driven(by: number)[0] }
    public func draws(in frame: EffectFrame) -> [EffectDraw] { laid(in: frame)?.draws(in: frame) ?? driven(in: frame) }
    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { laid(in: frame)?.refusals(in: frame) ?? refusals(of: driven(in: frame)) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        switch laid(in: frame) {
        case let laid?: try laid.reach(in: frame)
        case nil: try reach(of: driven(in: frame), in: frame)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        switch laid(in: frame) {
        case let laid?: try laid.encode(textures, in: frame, into: &graph)
        case nil: try encode(driven(in: frame), textures, in: frame, into: &graph)
        }
    }

    private func laid(in frame: EffectFrame) -> (any DrawnEffect)? { base.laid(by: [number], in: frame) }
    private func driven(in frame: EffectFrame) -> [EffectDraw] { base.draws(in: frame).driven(by: number) }
    private func rebuilt(around base: Base) -> Self { Self(base: base, number: number).with { driven in driven.name = name } }
}

extension DrivenEffect: WarpStep where Base: WarpStep {
    public var share: Varying { base.share }
    public var border: Warp.Border { base.border }
    public var edges: Warp.Edges { base.edges }

    public func maps(in frame: EffectFrame) -> [WarpMap] { base.maps(in: frame).driven(by: number) }

    public func laid(after earlier: Warp, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep {
        func driven(_ step: some WarpStep) -> any WarpStep { DrivenEffect<_>(base: step, number: number) }
        let step = driven(try base.laid(after: earlier, over: textures, in: frame, into: &graph))
        try step.maps(in: frame).lazy.compactMap(\.refusal).first?.raise()
        return step
    }
}

extension DrivenEffect: WrappedEffect { var layer: EffectLayer { .number(number) } }

extension DrivenEffect: FiniteSurfaceEffect {
    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { number.following.field.drivers.contains(.clock) ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DrawnEffect {
    public func varying<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following, storage: RecordStorage<Record>? = nil) -> DrivenEffect<Self> {
        DrivenEffect(base: self, number: EffectNumber(member, following: following, storage: storage))
    }

    fileprivate func laid(by numbers: [EffectNumber], in frame: EffectFrame) -> (any DrawnEffect)? {
        func isDrawn(_ number: EffectNumber) -> Bool { number.record != Warp.record && draws(in: frame).contains { draw in draw.draws(number.record) } }
        return switch self {
        case let warp as Warp: warp.with { warp in warp.numbers += numbers }
        case let wrapped as any WrappedEffect:
            (wrapped.base as? any DrawnEffect)?.laid(by: [wrapped.layer.number].compactMap(\.self) + numbers, in: frame).flatMap { inner in
                wrapped.layer.limit == nil ? inner : wrapped.layer.wrapping(inner) as? any DrawnEffect
            }
        case let step as any WarpStep where !numbers.contains(where: isDrawn): Warp { step }.with { warp in warp.numbers = numbers }
        default: nil
        }
    }
}

extension [EffectDraw] {
    fileprivate func driven(by number: EffectNumber) -> Self {
        let active = contains { draw in draw.isActive }
        let isDrawn = contains { draw in draw.draws(number.record) }
        return map { draw in active && !isDrawn ? draw.refused(by: number.absent) : draw.driven(by: number) }
    }
}

extension [WarpMap] {
    fileprivate func driven(by number: EffectNumber) -> Self {
        let isMoved = isEmpty || contains { map in map.record == number.record }
        return map { map in isMoved ? map.driven(by: CollectionOfOne(number)) : map.refused(by: number.absent) }
    }
}
