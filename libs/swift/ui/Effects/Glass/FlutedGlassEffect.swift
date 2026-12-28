public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FlutedGlassEffect: DrawnEffect {
    public var pitch: CGFloat = 14
    public var depth: CGFloat = 8
    public var crown: Float = 0
    public var shoulder: Float = 1
    public var angle: Angle = .zero
    public var blur: CGFloat = 1.5
    public var highlight: Float = 0.48
    public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_n_bk7.index, index: 1.52, spread: 0)
    public var preservesText: Float = 0.7
    public var strength: Float = 1
    public var phase: Double = 0
    public var lighting: MaterialLighting = MaterialLighting(roughness: 0.24)
    public var crossBlur: Float = 0.25
    public var valleyTransmittance: Float = 0.86
    public var textContrast: ClosedRange<Float> = 0.06...0.44
    public var reflectance: SIMD2<Float> = SIMD2(0.28, 1.45)

    public var authoredColors: Set<Color> { Set(lighting.glassLightColors) }

    public var degradesOnReduceTransparency: Bool { true }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let thickness = Float(max(depth, 0))
        let body = lighting.glass(
            in: context, lens: glass.held, reflectance: pointwiseMax(reflectance, .zero) * min(max(highlight, 0), 1), transmission: .clear, thickness: thickness, lift: thickness,
            frost: Float(max(blur, 0)), opacity: min(max(strength, 0), 1))
        let record = shader_fluted_glass(
            glass: body.record, across: angle.direction, contrast: SIMD2(textContrast.lowerBound, textContrast.upperBound), crown: min(max(crown, 0), 1), pitch: Float(max(pitch, context.pixelLength)),
            phase: Float(phase.truncatingRemainder(dividingBy: 1)), legibility: min(max(preservesText, 0), 1), cross_blur: max(0, crossBlur), valley: min(max(valleyTransmittance, 0), 1),
            shoulder: min(max(shoulder, 0), 1))
        let reach = body.reach(minimum: record.legibility > 0 ? Float(context.pixelLength) : 0) { shift in hypot(shift, body.record.frost * record.cross_blur) }
        return body.draw(GlassFunction.fluted, record, reach: reach)
    }
}
