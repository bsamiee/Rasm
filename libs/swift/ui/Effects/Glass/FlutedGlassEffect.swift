public import CoreGraphics
public import EffectsLayout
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
        let reflection = lighting.glassLighting(in: context)
        let record = FlutedGlassRecord(
            lighting: reflection.record, across: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), contrast: SIMD2(textContrast.lowerBound, textContrast.upperBound),
            reflectance: pointwiseMax(reflectance, .zero), profile: profile, pitch: Float(max(pitch, context.pixelLength)), depth: Float(max(depth, 0)) * scale, diffusion: Float(max(blur, 0)) * scale,
            phase: Float(phase.truncatingRemainder(dividingBy: 1)), rim: min(max(highlight, 0), 1), index: max(refractiveIndex, 1), legibility: min(max(preservesText, 0), 1),
            opacity: min(max(strength, 0), 1), cross_blur: max(0, crossBlur), valley: min(max(valleyTransmittance, 0), 1), shoulder: min(max(flatShoulder, 0), 1))
        let across = pointwiseMax(record.across, -record.across)
        let along = SIMD2(across.y, across.x)
        let inverseIndex = 1 / record.index
        let bend = record.depth * max(0, 1 - inverseIndex * inverseIndex).squareRoot()
        let cross = record.diffusion * record.cross_blur
        let reach = pointwiseMax(across * Float(context.pixelLength), along * record.diffusion + across * bend)
        let spread = pointwiseMax(reach, across * (bend + cross))
        return EffectDraw(GlassFunction.fluted, record, payload: reflection.lights, reach: CGSize(width: CGFloat(spread.x), height: CGFloat(spread.y)))
    }
}
