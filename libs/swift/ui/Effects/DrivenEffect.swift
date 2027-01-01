internal import Algorithms
internal import Containers
internal import Encoding
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct DrivenEffect<Base: DrawnEffect>: DrawnEffect, EffectGroup {
    public let base: Base
    var name: String?
    let number: EffectNumber

    public var drivers: EffectDriver { isShown ? base.drivers.union(number.following.field.drivers) : [] }
    public var authoredColors: [EffectColor] { base.authoredColors + number.following.authoredColors }
    public var parts: [any Effect] { [base] }
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, name: name, number: number) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, name: name, number: number) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        switch laid(in: frame) {
        case let laid?: return laid.draw(in: frame)
        case nil:
            let draw = base.draw(in: frame)
            return draw.isActive && !draw.draws(number.record) ? draw.refused(by: number.absent) : draw.driven(by: number)
        }
    }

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

    private func driven(in frame: EffectFrame) -> [EffectDraw] {
        let draws = base.draws(in: frame)
        let absent = draws.contains(where: \.isActive) && !draws.contains { $0.draws(number.record) }
        return draws.map { absent ? $0.refused(by: number.absent) : $0.driven(by: number) }
    }

    private func laid(in frame: EffectFrame) -> (any DrawnEffect)? {
        let (inner, _, limits, followers) = composition
        func drawsFollower(_ step: any WarpStep) -> Bool {
            let records = followers.lazy.map(\.number.record).filter { $0 != Warp.record }
            return !records.isEmpty && step.draws(in: frame).contains { draw in records.contains(where: draw.draws) }
        }
        let warp: Warp? =
            switch inner {
            case let warp as Warp: warp
            case let step as any WarpStep where !drawsFollower(step): Warp { step }
            default: nil
            }
        return warp.map { warp in
            let driven = warp.with { warp in warp.numbers += followers.map(\.number) }
            return limits.reduce(driven as any DrawnEffect) { effect, limit in effect.limited(by: limit) }
        }
    }
}

extension DrivenEffect: WarpStep where Base: WarpStep {
    public var share: Varying { base.share }
    public var border: Warp.Border { base.border }
    public var edges: Warp.Edges { base.edges }

    public func maps(in frame: EffectFrame) -> [WarpMap] {
        let maps = base.maps(in: frame)
        let matches = maps.contains { $0.record == number.record }
        return maps.map { matches ? $0.driven(by: CollectionOfOne(number)) : $0.refused(by: number.absent) }
    }

    public func laid(after earlier: Warp, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep {
        func driven(_ step: some WarpStep) -> any WarpStep { DrivenEffect<_>(base: step, name: name, number: number) }
        let step = driven(try base.laid(after: earlier, over: textures, in: frame, into: &graph))
        try step.maps(in: frame).firstNonNil(\.refusal)?.raise()
        return step
    }
}

extension DrivenEffect: WrappedEffect { var layer: EffectLayer { .number(number) } }

extension DrivenEffect: FiniteSurfaceEffect { func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { number.following.field.drivers.contains(.clock) ? nil : base.windows(in: frame) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DrawnEffect {
    public func varying<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following, storage: RecordStorage<Record>? = nil) -> DrivenEffect<Self> {
        DrivenEffect(base: self, number: EffectNumber(member, following: following, storage: storage))
    }

    fileprivate func limited(by limit: EffectLimit) -> any DrawnEffect { Limited(base: self, limit: limit) }
}
