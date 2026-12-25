public import CoreGraphics
public import EffectsLayout
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct FlutedGlassEffect: DrawnEffect {
    public var profile: RibProfile
    public var pitch: CGFloat
    public var angle: Angle
    public var depth: CGFloat
    public var blur: CGFloat
    public var highlight: Float
    public var refractiveIndex: Float
    public var preservesText: Float
    public var strength: Float
    public var phase: Double
    public var lighting: MaterialLighting
    public var crossBlur: Float
    public var valleyTransmittance: Float
    public var flatShoulder: Float
    public var textContrast: ClosedRange<Float>
    public var reflectance: SIMD2<Float>

    public init(
        pitch: CGFloat = 14, depth: CGFloat = 8, profile: RibProfile = .rounded, angle: Angle = .zero, blur: CGFloat = 1.5, highlight: Float = 0.48, refractiveIndex: Float = 1.52,
        preservesText: Float = 0.7, strength: Float = 1, phase: Double = 0, lighting: MaterialLighting = MaterialLighting(roughness: 0.24), crossBlur: Float = 0.25, valleyTransmittance: Float = 0.86,
        flatShoulder: Float = 0.28, textContrast: ClosedRange<Float> = 0.06...0.44, reflectance: SIMD2<Float> = SIMD2(0.28, 1.45)
    ) {
        self.profile = profile
        self.pitch = pitch
        self.angle = angle
        self.depth = depth
        self.blur = blur
        self.highlight = highlight
        self.refractiveIndex = refractiveIndex
        self.preservesText = preservesText
        self.strength = strength
        self.phase = phase
        self.lighting = lighting
        self.crossBlur = crossBlur
        self.valleyTransmittance = valleyTransmittance
        self.flatShoulder = flatShoulder
        self.textContrast = textContrast
        self.reflectance = reflectance
    }

    public var authoredColors: Set<Color> { Set(lighting.glassLightColors) }

    public var degradesOnReduceTransparency: Bool { true }

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let body = lighting.glass(
            in: context, lens: LensGlass(curve: dielectric_n_bk7.index, index: max(refractiveIndex, 1), spread: 0), reflectance: pointwiseMax(reflectance, .zero) * min(max(highlight, 0), 1),
            thickness: Float(max(depth, 0)) * scale, lift: Float(max(depth, 0)) * scale, frost: Float(max(blur, 0)) * scale, opacity: min(max(strength, 0), 1))
        let record = FlutedGlassRecord(
            glass: body.record, across: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), contrast: SIMD2(textContrast.lowerBound, textContrast.upperBound), profile: profile,
            pitch: Float(max(pitch, context.pixelLength)), phase: Float(phase.truncatingRemainder(dividingBy: 1)), legibility: min(max(preservesText, 0), 1), crossBlur: max(0, crossBlur),
            valley: min(max(valleyTransmittance, 0), 1), shoulder: min(max(flatShoulder, 0), 1))
        return EffectDraw(GlassFunction.fluted, record, payload: body.lamps, colors: GlassEffect.absentInks, reach: body.reach())
    }
}
