public import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FlutedGlassEffect: DrawnEffect {
    public var pitch: CGFloat = 14
    public var depth: CGFloat = 8
    public var profile: RibProfile = .rounded
    public var angle: Angle = .zero
    public var blur: CGFloat = 1.5
    public var highlight: Float = 0.48
    public var refractiveIndex: Float = 1.52
    public var preservesText: Float = 0.7
    public var strength: Float = 1
    public var phase: Double = 0
    public var lighting: MaterialLighting = MaterialLighting(roughness: 0.24)
    public var crossBlur: Float = 0.25
    public var valleyTransmittance: Float = 0.86
    public var flatShoulder: Float = 0.28
    public var textContrast: ClosedRange<Float> = 0.06...0.44
    public var reflectance: SIMD2<Float> = SIMD2(0.28, 1.45)

    public var authoredColors: Set<Color> { Set(lighting.glassLightColors) }

    public var degradesOnReduceTransparency: Bool { true }

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let reflection = lighting.glassLighting(in: context)
        let record = FlutedGlassRecord(
            lighting: reflection.record, across: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), contrast: SIMD2(textContrast.lowerBound, textContrast.upperBound),
            reflectance: pointwiseMax(reflectance, .zero), profile: profile, pitch: Float(max(pitch, context.pixelLength)), depth: Float(max(depth, 0)) * scale, diffusion: Float(max(blur, 0)) * scale,
            phase: Float(phase.truncatingRemainder(dividingBy: 1)), rim: min(max(highlight, 0), 1), index: max(refractiveIndex, 1), legibility: min(max(preservesText, 0), 1),
            opacity: min(max(strength, 0), 1), crossBlur: max(0, crossBlur), valley: min(max(valleyTransmittance, 0), 1), shoulder: min(max(flatShoulder, 0), 1))
        let across = pointwiseMax(record.across, -record.across)
        let along = SIMD2(across.y, across.x)
        let inverseIndex = 1 / record.index
        let bend = record.depth * max(0, 1 - inverseIndex * inverseIndex).squareRoot()
        let cross = record.diffusion * record.crossBlur
        let reach = pointwiseMax(across * Float(context.pixelLength), along * record.diffusion + across * bend)
        let spread = pointwiseMax(reach, across * (bend + cross))
        return EffectDraw(GlassFunction.fluted, record, payload: reflection.lights, reach: CGSize(width: CGFloat(spread.x), height: CGFloat(spread.y)))
    }
}
