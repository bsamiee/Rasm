public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DrivenEffect<Base: DrawnEffect>: DrawnEffect {
    public let base: Base
    public let control: FieldControl
    fileprivate let record: String

    private var isMoving: Bool { control.following.field.isMoving }

    public var drivers: EffectDriver { isMoving ? base.drivers.union(.clock) : base.drivers }
    public var authoredColors: Set<Color> { base.authoredColors }
    public var degradesOnReduceTransparency: Bool { base.degradesOnReduceTransparency }
    public var resolvesOverTime: Bool { base.resolvesOverTime }
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, control: control, record: record) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, control: control, record: record) }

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
        DrivenEffect(base: self, control: FieldControl(member, following: following), record: String(describing: Record.self))
    }
}

extension DrivenEffect: FiniteSurfaceEffect {
    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { isMoving ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}
