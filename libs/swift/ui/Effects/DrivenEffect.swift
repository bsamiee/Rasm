public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct DrivenEffect<Base: DrawnEffect>: DrawnEffect {
    public let base: Base
    public let control: FieldControl
    private let record: String
    private let layout: RecordLayout

    internal init(base: Base, control: FieldControl, of record: String, in layout: RecordLayout) { (self.base, self.control, self.record, self.layout) = (base, control, record, layout) }

    private var isMoving: Bool { control.following.field.isMoving }

    public var drivers: EffectDriver { base.drivers.union(control.following.field.drivers) }
    public var authoredColors: [EffectColor] { base.authoredColors }
    public var degradesOnReduceTransparency: Bool { base.degradesOnReduceTransparency }
    public var resolvesOverTime: Bool { base.resolvesOverTime }
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, control: control, of: record, in: layout) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, control: control, of: record, in: layout) }

    public func sourceTime(at time: Double) -> Double { base.sourceTime(at: time) }

    public func draw(in frame: EffectFrame) -> EffectDraw { base.draw(in: frame).driven(by: control, of: record) }

    public func draws(in frame: EffectFrame) -> [EffectDraw] {
        let draws = base.draws(in: frame)
        let known = draws.filter { draw in draw.holds(record) }
        return draws.map { draw in known.isEmpty || draw.holds(record) ? draw.driven(by: control, of: record) : draw }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DrawnEffect {
    public func varying<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> DrivenEffect<Self> {
        DrivenEffect(base: self, control: FieldControl(member, following: following), of: String(describing: Record.self), in: RecordLayout(of: Record.self))
    }
}

extension DrivenEffect: WrappedEffect { internal var layer: EffectLayer { .control(control, of: record, place: layout.place(of: control) ?? "") } }

extension DrivenEffect: FiniteSurfaceEffect {
    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { isMoving ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}
