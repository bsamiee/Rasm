public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Emboss: DrawnEffect {
    public var strength: CGFloat = 1.25
    public var angle: Angle = .degrees(-45)
    public var grayMix: CGFloat = 0
    public var sampleRadius: CGFloat = 1
    public var midpoint: CGFloat = 0.5

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = effect_emboss(facing: angle.direction, strength: Float(strength), gray: Float(grayMix), radius: Float(sampleRadius * frame.context.pixelLength), midpoint: Float(midpoint))
        return EffectDraw(record, reach: CGSize(simd_abs(record.facing) * record.held.radius))
    }
}
