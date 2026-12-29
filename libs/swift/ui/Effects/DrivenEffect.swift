public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct DrivenEffect<Base: DrawnEffect>: DrawnEffect, EffectGroup {
    public let base: Base
    private let member: AuthoredRecord.Member
    private let record: String
    private let layout: RecordLayout

    init(base: Base, member: AuthoredRecord.Member, of record: String, in layout: RecordLayout) { (self.base, self.member, self.record, self.layout) = (base, member, record, layout) }

    private func drawing(in frame: EffectFrame) -> (warp: Warp?, draws: [EffectDraw]) {
        let draws = base.draws(in: frame)
        let targets = draws.lazy.filter { draw in draw.authored.name == record }
        switch self as? any WarpStep {
        case let step? where targets.allSatisfy(\.needsTextures): return (Warp { step }, [])
        case .some, nil:
            let all = targets.isEmpty
            return (nil, draws.map { draw in all || draw.authored.name == record ? draw.driven(by: member, of: record) : draw })
        }
    }

    public var drivers: EffectDriver { base.drivers.union(member.read?.drivers ?? []) }
    public var parts: [any Effect] { [base] }
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, member: member, of: record, in: layout) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, member: member, of: record, in: layout) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let warp = self is any WarpStep ? drawing(in: frame).warp : nil
        return warp?.draw(in: frame) ?? base.draw(in: frame).driven(by: member, of: record)
    }

    public func draws(in frame: EffectFrame) -> [EffectDraw] {
        let (warp, draws) = drawing(in: frame)
        return warp?.draws(in: frame) ?? draws
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let (warp, draws) = drawing(in: frame)
        return warp?.refusals(in: frame) ?? refusals(of: draws)
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        switch drawing(in: frame) {
        case (let warp?, _): try warp.reach(in: frame)
        case (nil, let draws): try reach(of: draws, in: frame)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        switch drawing(in: frame) {
        case (let warp?, _): try warp.encode(textures, in: frame, into: &graph)
        case (nil, let draws): try encode(draws, textures, in: frame, into: &graph)
        }
    }
}

extension DrivenEffect: WarpStep where Base: WarpStep {
    public var share: Varying { base.share }
    public var border: Warp.Border { base.border }
    public var edges: Warp.Edges { base.edges }

    public func maps(in frame: EffectFrame) -> [WarpMap] { base.maps(in: frame).map { map in map.driven(by: member, of: record) } }

    public func laid(after earlier: Warp, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep {
        func driven<Step: WarpStep>(_ step: Step) -> any WarpStep { DrivenEffect<Step>(base: step, member: member, of: record, in: layout) }
        let laid = driven(try base.laid(after: earlier, over: textures, in: frame, into: &graph))
        return laid.maps(in: frame).allSatisfy { map in map.refusal == nil } ? laid : self
    }
}

extension DrivenEffect: WrappedEffect { var layer: EffectLayer { .number(member, "\(record).\(layout.path(of: member) ?? "")") } }

extension DrivenEffect: FiniteSurfaceEffect {
    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { member.isMoving ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DrawnEffect {
    public func varying<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> DrivenEffect<Self> {
        DrivenEffect(base: self, member: FieldMember.varying(member, following: following).part, of: String(describing: Record.self), in: RecordLayout(of: Record.self))
    }
}
