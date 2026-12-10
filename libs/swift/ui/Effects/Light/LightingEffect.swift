public import CoreGraphics
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct PhysicalBloomAndGlare: LayerSurfaceEffect {
    public let threshold: CGFloat
    public let intensity: CGFloat
    public let radius: CGFloat
    public let knee: CGFloat
    public let tint: Color

    public init(
        threshold: CGFloat = 0.72,
        intensity: CGFloat = 0.85,
        radius: CGFloat = 16,
        knee: CGFloat = 0.25,
        tint: Color = .white,
    ) {
        self.threshold = min(max(threshold, 0), 2)
        self.intensity = max(0, intensity)
        self.radius = min(max(radius, 1), 48)
        self.knee = max(0.1, knee)
        self.tint = tint
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effectiveR = Float(radius) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tint),
            params0: SIMD4(Float(threshold), Float(intensity), effectiveR, Float(knee)),
        )
        return (ShaderCatalog.physicalBloom.shader(uniforms), CGSize(width: CGFloat(effectiveR), height: CGFloat(effectiveR)))
    }
}

public struct ProceduralLensFlare: LayerSurfaceEffect {
    public let lightOrigin: UnitPoint
    public let intensity: CGFloat
    public let streakScale: CGFloat
    public let primaryTint: Color
    public let ghostTint: Color

    public init(
        lightOrigin: UnitPoint = UnitPoint(x: 0.25, y: 0.2),
        intensity: CGFloat = 0.75,
        streakScale: CGFloat = 1.0,
        primaryTint: Color = .white,
        ghostTint: Color = .cyan,
    ) {
        self.lightOrigin = lightOrigin
        self.intensity = max(0, intensity)
        self.streakScale = max(0.1, streakScale)
        self.primaryTint = primaryTint
        self.ghostTint = ghostTint
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let origin = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: lightOrigin.x, y: lightOrigin.y)
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(primaryTint),
            secondary: context.resolveRGBA(ghostTint),
            params0: SIMD4(Float(origin.x), Float(origin.y), Float(intensity), Float(streakScale)),
        )
        return (ShaderCatalog.proceduralLensFlare.shader(uniforms), .zero)
    }
}

public struct VolumetricGodRays: LayerSurfaceEffect {
    public let lightOrigin: UnitPoint
    public let density: CGFloat
    public let decay: CGFloat
    public let weight: CGFloat
    public let tint: Color

    public init(
        lightOrigin: UnitPoint = .top,
        density: CGFloat = 0.75,
        decay: CGFloat = 0.94,
        weight: CGFloat = 0.12,
        tint: Color = .white,
    ) {
        self.lightOrigin = lightOrigin
        self.density = min(max(density, 0.1), 1.5)
        self.decay = min(max(decay, 0.75), 0.99)
        self.weight = min(max(weight, 0), 0.4)
        self.tint = tint
    }

    public func layerShader(in size: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tint),
            params0: SIMD4(Float(lightOrigin.x), Float(lightOrigin.y), Float(density), Float(decay)),
            params1: SIMD4(Float(weight) * Float(budget.sampleScale), 0, 0, 0),
        )
        let pad = CGSize(width: size.width * 0.5, height: size.height * 0.5)
        return (ShaderCatalog.volumetricGodRays.shader(uniforms), pad)
    }
}

public struct SubjectRimLight: LayerSurfaceEffect {
    public let width: CGFloat
    public let angle: Angle
    public let intensity: CGFloat
    public let color: Color

    public init(
        width: CGFloat = 4,
        angle: Angle = .degrees(-45),
        intensity: CGFloat = 0.85,
        color: Color = .white,
    ) {
        self.width = min(max(width, 1), 16)
        self.angle = angle
        self.intensity = max(0, intensity)
        self.color = color
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let w = Float(width) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(color),
            params0: SIMD4(w, Float(cos(angle.radians)), Float(sin(angle.radians)), Float(intensity)),
        )
        return (ShaderCatalog.subjectRimLight.shader(uniforms), CGSize(width: CGFloat(w), height: CGFloat(w)))
    }
}

public struct LayerStylesSDF: LayerSurfaceEffect {
    public let glowRadius: CGFloat
    public let outerGlowStrength: CGFloat
    public let innerGlowStrength: CGFloat
    public let outerGlowColor: Color
    public let innerGlowColor: Color

    public init(
        glowRadius: CGFloat = 6,
        outerGlowStrength: CGFloat = 0.65,
        innerGlowStrength: CGFloat = 0.25,
        outerGlowColor: Color = .accentColor,
        innerGlowColor: Color = .white,
    ) {
        self.glowRadius = min(max(glowRadius, 1), 18)
        self.outerGlowStrength = max(0, outerGlowStrength)
        self.innerGlowStrength = max(0, innerGlowStrength)
        self.outerGlowColor = outerGlowColor
        self.innerGlowColor = innerGlowColor
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let r = Float(glowRadius)
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(outerGlowColor),
            secondary: context.resolveRGBA(innerGlowColor),
            params0: SIMD4(r, Float(outerGlowStrength), Float(innerGlowStrength), 0),
        )
        return (ShaderCatalog.layerStylesSDF.shader(uniforms), CGSize(width: CGFloat(r), height: CGFloat(r)))
    }
}

public struct BacklitIconTile: LayerSurfaceEffect {
    public let cornerRadius: CGFloat
    public let glowFalloff: CGFloat
    public let glowStrength: CGFloat
    public let glowColor: Color
    public let tileColor: Color

    public init(
        cornerRadius: CGFloat = 14,
        glowFalloff: CGFloat = 10,
        glowStrength: CGFloat = 0.5,
        glowColor: Color = .accentColor,
        tileColor: Color = .black,
    ) {
        self.cornerRadius = max(0, cornerRadius)
        self.glowFalloff = max(2, glowFalloff)
        self.glowStrength = max(0, glowStrength)
        self.glowColor = glowColor
        self.tileColor = tileColor
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(glowColor),
            secondary: context.resolveRGBA(tileColor),
            params0: SIMD4(Float(cornerRadius), Float(glowFalloff), Float(glowStrength), 0),
        )
        return (ShaderCatalog.backlitIconTile.shader(uniforms), .zero)
    }
}

public struct AmbientWashAndSwirlMesh: ColorSurfaceEffect {
    public let primaryColor: Color?
    public let secondaryColor: Color?
    public let speed: CGFloat
    public let intensity: CGFloat

    public init(
        primaryColor: Color? = nil,
        secondaryColor: Color? = nil,
        speed: CGFloat = 0.5,
        intensity: CGFloat = 0.25,
    ) {
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.speed = max(0, speed)
        self.intensity = min(max(intensity, 0), 1)
    }

    public var requiresClock: Bool { speed > 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let primaryRGBA = primaryColor.map(context.resolveRGBA) ?? context.theme.accent
        let secondaryRGBA = secondaryColor.map(context.resolveRGBA) ?? context.theme.surface
        let uniforms = EffectUniforms(
            primary: primaryRGBA,
            secondary: secondaryRGBA,
            params0: SIMD4(Float(speed), Float(intensity), 0, 0),
            time: Float(context.time),
        )
        return ShaderCatalog.ambientWashMesh.shader(uniforms)
    }
}

public struct RadianceCascades2DGI: LayerSurfaceEffect {
    public let reach: CGFloat
    public let intensity: CGFloat
    public let emissionThreshold: CGFloat

    public init(reach: CGFloat = 32, intensity: CGFloat = 0.65, emissionThreshold: CGFloat = 0.55) {
        self.reach = min(max(reach, 4), 96)
        self.intensity = max(0, intensity)
        self.emissionThreshold = min(max(emissionThreshold, 0), 1.5)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        ShaderCatalog.radianceCascadesGI.scaledOffsetPass(
            scale: reach,
            budget: budget,
            p1: intensity,
            p2: emissionThreshold,
        )
    }
}

public struct ScreenSpaceIndirectLighting: LayerSurfaceEffect {
    public let radius: CGFloat
    public let aoStrength: CGFloat
    public let bounceStrength: CGFloat

    public init(radius: CGFloat = 14, aoStrength: CGFloat = 0.45, bounceStrength: CGFloat = 0.35) {
        self.radius = min(max(radius, 2), 36)
        self.aoStrength = min(max(aoStrength, 0), 1)
        self.bounceStrength = max(0, bounceStrength)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        ShaderCatalog.screenSpaceIndirectLighting.scaledOffsetPass(
            scale: radius,
            budget: budget,
            p1: aoStrength,
            p2: bounceStrength,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PhysicalBloomAndGlare {
    public static func bloom(threshold: CGFloat = 0.72, intensity: CGFloat = 0.85, radius: CGFloat = 16) -> PhysicalBloomAndGlare {
        PhysicalBloomAndGlare(threshold: threshold, intensity: intensity, radius: radius)
    }
}

extension SurfaceEffect where Self == ProceduralLensFlare {
    public static func lensFlare(lightOrigin: UnitPoint = UnitPoint(x: 0.25, y: 0.2), intensity: CGFloat = 0.75) -> ProceduralLensFlare {
        ProceduralLensFlare(lightOrigin: lightOrigin, intensity: intensity)
    }
}

extension SurfaceEffect where Self == VolumetricGodRays {
    public static func godRays(lightOrigin: UnitPoint = .top, density: CGFloat = 0.75, weight: CGFloat = 0.12) -> VolumetricGodRays {
        VolumetricGodRays(lightOrigin: lightOrigin, density: density, weight: weight)
    }
}

extension SurfaceEffect where Self == SubjectRimLight {
    public static func rimLight(width: CGFloat = 4, angle: Angle = .degrees(-45), intensity: CGFloat = 0.85, color: Color = .white) -> SubjectRimLight {
        SubjectRimLight(width: width, angle: angle, intensity: intensity, color: color)
    }
}

extension SurfaceEffect where Self == LayerStylesSDF {
    public static func layerGlow(radius: CGFloat = 6, outerStrength: CGFloat = 0.65, color: Color = .accentColor) -> LayerStylesSDF {
        LayerStylesSDF(glowRadius: radius, outerGlowStrength: outerStrength, outerGlowColor: color)
    }
}

extension SurfaceEffect where Self == BacklitIconTile {
    public static func backlitIconTile(
        cornerRadius: CGFloat = 14,
        glowFalloff: CGFloat = 10,
        glowStrength: CGFloat = 0.5,
        glowColor: Color = .accentColor,
        tileColor: Color = .black,
    ) -> BacklitIconTile {
        BacklitIconTile(
            cornerRadius: cornerRadius,
            glowFalloff: glowFalloff,
            glowStrength: glowStrength,
            glowColor: glowColor,
            tileColor: tileColor,
        )
    }
}

extension SurfaceEffect where Self == AmbientWashAndSwirlMesh {
    public static func ambientWash(speed: CGFloat = 0.5, intensity: CGFloat = 0.25) -> AmbientWashAndSwirlMesh {
        AmbientWashAndSwirlMesh(speed: speed, intensity: intensity)
    }
}

extension SurfaceEffect where Self == RadianceCascades2DGI {
    public static func radianceCascades(reach: CGFloat = 32, intensity: CGFloat = 0.65) -> RadianceCascades2DGI {
        RadianceCascades2DGI(reach: reach, intensity: intensity)
    }
}

extension SurfaceEffect where Self == ScreenSpaceIndirectLighting {
    public static func indirectLighting(radius: CGFloat = 14, aoStrength: CGFloat = 0.45, bounceStrength: CGFloat = 0.35) -> ScreenSpaceIndirectLighting {
        ScreenSpaceIndirectLighting(radius: radius, aoStrength: aoStrength, bounceStrength: bounceStrength)
    }
}
