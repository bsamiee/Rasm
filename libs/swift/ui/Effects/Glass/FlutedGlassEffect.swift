public import CoreGraphics
public import EffectsLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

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

    public init(
        pitch: CGFloat = 14, depth: CGFloat = 8, profile: RibProfile = .rounded, angle: Angle = .zero, blur: CGFloat = 1.5, highlight: Float = 0.48, refractiveIndex: Float = 1.52,
        preservesText: Float = 0.7, strength: Float = 1, phase: Double = 0, lighting: MaterialLighting = MaterialLighting(roughness: 0.24)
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
    }

    public var authoredColors: Set<Color> { Set(lighting.lights.prefix(1).map(\.color)) }

    public var degradesOnReduceTransparency: Bool { true }

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let reflection = lighting.glassReflection(in: context)
        let record = FlutedGlassRecord(
            reflection: reflection.lobe, across: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), profile: profile, pitch: Float(max(pitch, context.pixelLength)),
            depth: Float(max(depth, 0)) * scale, diffusion: Float(max(blur, 0)) * scale, phase: Float(phase.truncatingRemainder(dividingBy: 1)), rim: min(max(highlight, 0), 1),
            index: max(refractiveIndex, 1), legibility: min(max(preservesText, 0), 1), opacity: min(max(strength, 0), 1))
        let reach = max(Float(context.pixelLength), record.depth + record.diffusion)
        return EffectDraw(GlassFunction.fluted, record, colors: [reflection.color], reach: GlassEffect.reach(reach))
    }
}
