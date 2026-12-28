public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct DrivenEffect<Base: DrawnEffect>: DrawnEffect, EffectGroup {
    public let base: Base
    private let member: AuthoredRecord.Member
    private let record: String
    private let layout: RecordLayout

    internal init(base: Base, member: AuthoredRecord.Member, of record: String, in layout: RecordLayout) { (self.base, self.member, self.record, self.layout) = (base, member, record, layout) }

    private func warp(in frame: EffectFrame) -> Warp? {
        let isDrawn = base.draws(in: frame).contains { draw in draw.holds(record) && !draw.needsTextures }
        return isDrawn ? nil : (self as? any WarpStep).map { step in Warp { step } }
    }

    public var drivers: EffectDriver { base.drivers.union(member.read?.drivers ?? []) }
    public var parts: [any Effect] { [base] }
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, member: member, of: record, in: layout) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, member: member, of: record, in: layout) }

    public func draw(in frame: EffectFrame) -> EffectDraw { warp(in: frame)?.draw(in: frame) ?? base.draw(in: frame).driven(by: member, of: record) }

    public func draws(in frame: EffectFrame) -> [EffectDraw] {
        switch warp(in: frame) {
        case let warp?: return warp.draws(in: frame)
        case nil:
            let draws = base.draws(in: frame)
            let known = draws.filter { draw in draw.holds(record) }
            return draws.map { draw in known.isEmpty || draw.holds(record) ? draw.driven(by: member, of: record) : draw }
        }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { warp(in: frame)?.refusals(in: frame) ?? refusals(of: draws(in: frame)) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        switch warp(in: frame) {
        case let warp?: try warp.reach(in: frame)
        case nil: try reach(of: draws(in: frame), in: frame)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        switch warp(in: frame) {
        case let warp?: try warp.encode(textures, in: frame, into: &graph)
        case nil: try encode(draws(in: frame), textures, in: frame, into: &graph)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DrawnEffect {
    public func varying<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> DrivenEffect<Self> {
        DrivenEffect(base: self, member: FieldMember.varying(member, following: following).part, of: String(describing: Record.self), in: RecordLayout(of: Record.self))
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

extension DrivenEffect: WrappedEffect { internal var layer: EffectLayer { .number(member, "\(record).\(layout.path(of: member) ?? "")") } }

extension DrivenEffect: FiniteSurfaceEffect {
    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { member.isMoving ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}
