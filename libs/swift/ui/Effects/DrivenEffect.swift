public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DrivenEffect<Base: DrawnEffect>: DrawnEffect {
    public let base: Base
    public let control: FieldControl
    private let record: String
    private let isMoving: Bool

    fileprivate init(_ base: Base, record: String, control: FieldControl) {
        (self.base, self.record, self.control) = (base, record, control)
        isMoving = control.following.field.isMoving
    }

    public var drivers: EffectDriver { isMoving ? base.drivers.union(.clock) : base.drivers }
    public var authoredColors: Set<Color> { base.authoredColors }
    public var degradesOnReduceTransparency: Bool { base.degradesOnReduceTransparency }
    public var resolvesOverTime: Bool { base.resolvesOverTime }
    public var withoutFlashes: Self { Self(base.withoutFlashes, record: record, control: control) }
    public var withoutTransparency: Self { Self(base.withoutTransparency, record: record, control: control) }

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
        DrivenEffect(self, record: String(describing: Record.self), control: FieldControl(member, following: following))
    }
}

extension DrivenEffect: FiniteSurfaceEffect {
    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { isMoving ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}
