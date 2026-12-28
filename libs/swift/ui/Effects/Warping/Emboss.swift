public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Emboss: DrawnEffect {
    public var strength: CGFloat = 1.25
    public var angle: Angle = .degrees(-45)
    public var grayMix: CGFloat = 0
    public var sampleRadius: CGFloat = 1
    public var midpoint: CGFloat = 0.5

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = effect_emboss(
            facing: angle.direction, strength: Float(strength), gray: Float(min(max(grayMix, 0), 1)), radius: Float(sampleRadius * frame.context.pixelLength), midpoint: Float(min(max(midpoint, 0), 1)))
        return record.radius.isFinite && record.radius >= 0 && record.facing.x.isFinite && record.facing.y.isFinite && record.strength.isFinite
            ? EffectDraw(WarpFunction.emboss, record, reach: simd_abs(record.facing) * record.radius) : .unchanged
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Emboss { public static var emboss: Self { Self() } }
