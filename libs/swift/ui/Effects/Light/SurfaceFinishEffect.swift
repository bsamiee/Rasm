public import CoreGraphics
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct IridescentFoil: ColorSurfaceEffect {
    public enum Variant: UInt32, Hashable, CaseIterable, Sendable {
        case rainbow = 0
        case etched = 1
        case liquid = 2
        case crackedIce = 3
    }

    public let variant: Variant
    public let intensity: CGFloat
    public let scale: CGFloat
    public let phaseShift: CGFloat
    public let tint: Color

    public init(
        variant: Variant = .rainbow,
        intensity: CGFloat = 0.55,
        scale: CGFloat = 1.5,
        phaseShift: CGFloat = 0,
        tint: Color = .white,
    ) {
        self.variant = variant
        self.intensity = min(max(intensity, 0), 1)
        self.scale = max(0.25, scale)
        self.phaseShift = phaseShift
        self.tint = tint
    }

    public var requiresClock: Bool { true }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let loc = context.interaction.normalizedLocation
        let tilt = context.interaction.isActive ? SIMD2(Float(loc.x - 0.5) * 2.0, Float(loc.y - 0.5) * 2.0) : SIMD2<Float>(0.6, 0.4)
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tint),
            params0: SIMD4(tilt.x, tilt.y, Float(scale), Float(intensity)),
            params1: SIMD4(Float(phaseShift), 0, 0, 0),
            mode: variant.rawValue,
            time: Float(context.time),
        )
        return ShaderCatalog.iridescentFoil.shader(uniforms)
    }
}

public struct MicroGlitter: ColorSurfaceEffect {
    public let density: CGFloat
    public let threshold: CGFloat
    public let tint: Color
    public let opacity: CGFloat

    public init(
        density: CGFloat = 64,
        threshold: CGFloat = 0.88,
        tint: Color = .white,
        opacity: CGFloat = 0.85,
    ) {
        self.density = min(max(density, 8), 256)
        self.threshold = min(max(threshold, 0.05), 0.99)
        self.tint = tint
        self.opacity = min(max(opacity, 0), 1)
    }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        var tintRGBA = context.resolveRGBA(tint)
        tintRGBA.w *= Float(opacity)
        let loc = context.interaction.normalizedLocation
        let tilt = context.interaction.isActive ? SIMD2(Float(loc.x - 0.5) * 1.4, Float(loc.y - 0.5) * 1.4) : SIMD2<Float>(0.2, -0.2)
        let uniforms = EffectUniforms(
            primary: tintRGBA,
            params0: SIMD4(Float(density), Float(threshold), tilt.x, tilt.y),
        )
        return ShaderCatalog.microGlitter.shader(uniforms)
    }
}

public struct MetallicCoat: ColorSurfaceEffect {
    public let roughness: CGFloat
    public let metalness: CGFloat
    public let brushAmount: CGFloat
    public let tint: Color
    public let specularColor: Color

    public init(
        roughness: CGFloat = 0.28,
        metalness: CGFloat = 0.75,
        brushAmount: CGFloat = 0.35,
        tint: Color = .gray,
        specularColor: Color = .white,
    ) {
        self.roughness = min(max(roughness, 0.02), 1)
        self.metalness = min(max(metalness, 0), 1)
        self.brushAmount = max(0, brushAmount)
        self.tint = tint
        self.specularColor = specularColor
    }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let loc = context.interaction.normalizedLocation
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tint),
            secondary: context.resolveRGBA(specularColor),
            params0: SIMD4(Float(roughness), Float(metalness), Float(brushAmount), 0),
            params1: SIMD4(Float(loc.x), Float(loc.y), 0, 0),
        )
        return ShaderCatalog.metallicCoat.shader(uniforms)
    }
}

public struct SpecularSweepGlare: ColorSurfaceEffect {
    public let angle: Angle
    public let progress: CGFloat?
    public let width: CGFloat
    public let intensity: CGFloat
    public let tint: Color

    public init(
        angle: Angle = .degrees(35),
        progress: CGFloat? = nil,
        width: CGFloat = 0.18,
        intensity: CGFloat = 0.6,
        tint: Color = .white,
    ) {
        self.angle = angle
        self.progress = progress.map { min(max($0, 0), 1) }
        self.width = max(0.02, width)
        self.intensity = max(0, intensity)
        self.tint = tint
    }

    public var requiresClock: Bool { progress == nil }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let resolvedProgress = progress ?? CGFloat((context.time * 0.45).truncatingRemainder(dividingBy: 1.0))
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tint),
            params0: SIMD4(Float(cos(angle.radians)), Float(sin(angle.radians)), Float(resolvedProgress), Float(width)),
            params1: SIMD4(Float(intensity), 0, 0, 0),
        )
        return ShaderCatalog.specularSweep.shader(uniforms)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == IridescentFoil {
    public static func foil(_ variant: IridescentFoil.Variant = .rainbow, intensity: CGFloat = 0.55, scale: CGFloat = 1.5) -> IridescentFoil {
        IridescentFoil(variant: variant, intensity: intensity, scale: scale)
    }
}

extension SurfaceEffect where Self == MicroGlitter {
    public static func glitter(density: CGFloat = 64, threshold: CGFloat = 0.88, tint: Color = .white) -> MicroGlitter {
        MicroGlitter(density: density, threshold: threshold, tint: tint)
    }
}

extension SurfaceEffect where Self == MetallicCoat {
    public static func metallicCoat(roughness: CGFloat = 0.28, metalness: CGFloat = 0.75, brushAmount: CGFloat = 0.35) -> MetallicCoat {
        MetallicCoat(roughness: roughness, metalness: metalness, brushAmount: brushAmount)
    }
}

extension SurfaceEffect where Self == SpecularSweepGlare {
    public static func specularSweep(angle: Angle = .degrees(35), progress: CGFloat? = nil, width: CGFloat = 0.18, intensity: CGFloat = 0.6) -> SpecularSweepGlare {
        SpecularSweepGlare(angle: angle, progress: progress, width: width, intensity: intensity)
    }
}
