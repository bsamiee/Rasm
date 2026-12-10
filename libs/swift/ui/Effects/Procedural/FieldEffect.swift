public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import Motion
internal import ShaderABI
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ThemeBackdropEffect: ColorSurfaceEffect {
    public let speed: CGFloat
    public let accentStrength: CGFloat
    public let seed: UInt32

    public init(speed: CGFloat = 0.35, accentStrength: CGFloat = 0.45, seed: UInt32 = 1) {
        self.speed = max(0, speed)
        self.accentStrength = min(max(accentStrength, 0), 1)
        self.seed = seed
    }

    public var requiresClock: Bool { speed > 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.theme.accent,
            secondary: context.theme.canvas,
            params0: SIMD4(Float(speed), Float(accentStrength), 0, 0),
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.themeBackdrop.shader(uniforms)
    }
}

public struct WarpStarfieldAndNebula: ColorSurfaceEffect {
    public let speed: CGFloat
    public let density: CGFloat
    public let nebulaMix: CGFloat
    public let starColor: Color
    public let nebulaColor: Color
    public let seed: UInt32

    public init(
        speed: CGFloat = 0.6,
        density: CGFloat = 36,
        nebulaMix: CGFloat = 0.35,
        starColor: Color = .white,
        nebulaColor: Color = .indigo,
        seed: UInt32 = 42,
    ) {
        self.speed = speed
        self.density = min(max(density, 8), 128)
        self.nebulaMix = min(max(nebulaMix, 0), 1)
        self.starColor = starColor
        self.nebulaColor = nebulaColor
        self.seed = seed
    }

    public var requiresClock: Bool { speed != 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(starColor),
            secondary: context.resolveRGBA(nebulaColor),
            params0: SIMD4(Float(speed), Float(density), Float(nebulaMix), 0),
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.warpStarfieldNebula.shader(uniforms)
    }
}

public struct VolumetricDepthFog: ColorSurfaceEffect {
    public let density: CGFloat
    public let scale: CGFloat
    public let speed: CGFloat
    public let fogColor: Color
    public let seed: UInt32

    public init(
        density: CGFloat = 0.9,
        scale: CGFloat = 3.5,
        speed: CGFloat = 0.25,
        fogColor: Color = .gray,
        seed: UInt32 = 5,
    ) {
        self.density = min(max(density, 0), 3)
        self.scale = max(0.5, scale)
        self.speed = speed
        self.fogColor = fogColor
        self.seed = seed
    }

    public var requiresClock: Bool { speed != 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(fogColor),
            params0: SIMD4(Float(density), Float(scale), Float(speed), 0),
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.volumetricDepthFog.shader(uniforms)
    }
}

public struct MultiBasisNoiseField: ColorSurfaceEffect {
    public enum Basis: UInt32, Hashable, CaseIterable, Sendable {
        case gradient = 0
        case voronoi = 1
        case wave = 2
    }

    public let basis: Basis
    public let scale: CGFloat
    public let speed: CGFloat
    public let opacity: CGFloat
    public let primaryColor: Color
    public let secondaryColor: Color
    public let seed: UInt32

    public init(
        basis: Basis = .gradient,
        scale: CGFloat = 6,
        speed: CGFloat = 0.2,
        opacity: CGFloat = 0.5,
        primaryColor: Color = .white,
        secondaryColor: Color = .black,
        seed: UInt32 = 9,
    ) {
        self.basis = basis
        self.scale = max(1, scale)
        self.speed = speed
        self.opacity = min(max(opacity, 0), 1)
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.seed = seed
    }

    public var requiresClock: Bool { speed != 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(primaryColor),
            secondary: context.resolveRGBA(secondaryColor),
            params0: SIMD4(Float(scale), Float(speed), Float(opacity), 0),
            mode: basis.rawValue,
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.multiBasisNoiseField.shader(uniforms)
    }
}

public struct PlasmaAndVolumetricEnergy: ColorSurfaceEffect, ComputeEffect {
    public let frequency: CGFloat
    public let speed: CGFloat
    public let intensity: CGFloat
    public let primaryColor: Color
    public let secondaryColor: Color

    public init(
        frequency: CGFloat = 6,
        speed: CGFloat = 1.4,
        intensity: CGFloat = 0.65,
        primaryColor: Color = .cyan,
        secondaryColor: Color = .purple,
    ) {
        self.frequency = max(1, frequency)
        self.speed = speed
        self.intensity = min(max(intensity, 0), 1)
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
    }

    public var requiresClock: Bool { speed != 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(primaryColor),
            secondary: context.resolveRGBA(secondaryColor),
            params0: SIMD4(Float(frequency), Float(speed), Float(intensity), 0),
            time: Float(context.time),
        )
        return ShaderCatalog.plasmaEnergyField.shader(uniforms)
    }

    public func encode(
        source _: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget _: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let uniforms = rasm_plasma_uniforms(
            bounds: SIMD4(0, 0, Float(destination.width), Float(destination.height)),
            time: Float(context.time),
            frequency: Float(frequency),
            speed: Float(speed),
            intensity: Float(intensity),
        )
        try EffectLibrary.dispatchCompute(
            functionName: "field_procedural_plasma",
            label: "Effects.PlasmaEnergyField",
            uniforms: uniforms,
            source: nil,
            destination: destination,
            into: &graph,
        )
    }
}

public struct ProceduralLightningBolt: ColorSurfaceEffect {
    public let start: UnitPoint
    public let end: UnitPoint
    public let jitter: CGFloat
    public let thickness: CGFloat
    public let coreColor: Color
    public let glowColor: Color
    public let seed: UInt32

    public init(
        start: UnitPoint = .topLeading,
        end: UnitPoint = .bottomTrailing,
        jitter: CGFloat = 0.12,
        thickness: CGFloat = 0.012,
        coreColor: Color = .white,
        glowColor: Color = .cyan,
        seed: UInt32 = 31,
    ) {
        self.start = start
        self.end = end
        self.jitter = max(0, jitter)
        self.thickness = max(0.004, thickness)
        self.coreColor = coreColor
        self.glowColor = glowColor
        self.seed = seed
    }

    public var requiresClock: Bool { true }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(coreColor),
            secondary: context.resolveRGBA(glowColor),
            params0: SIMD4(Float(start.x), Float(start.y), Float(end.x), Float(end.y)),
            params1: SIMD4(Float(jitter), Float(thickness), 0, 0),
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.proceduralLightningBolt.shader(uniforms)
    }
}

public struct AntiAliasedPatternsAndGrids: ColorSurfaceEffect {
    public enum Pattern: UInt32, Hashable, CaseIterable, Sendable {
        case grid = 0
        case dots = 1
        case checker = 2
    }

    public let pattern: Pattern
    public let spacing: CGFloat
    public let strokeWidth: CGFloat
    public let dotRadius: CGFloat
    public let color: Color
    public let opacity: CGFloat

    public init(
        pattern: Pattern = .dots,
        spacing: CGFloat = 20,
        strokeWidth: CGFloat = 1,
        dotRadius: CGFloat = 2,
        color: Color = .white,
        opacity: CGFloat = 0.25,
    ) {
        self.pattern = pattern
        self.spacing = max(4, spacing)
        self.strokeWidth = max(0.75, strokeWidth)
        self.dotRadius = max(1.5, dotRadius)
        self.color = color
        self.opacity = min(max(opacity, 0), 1)
    }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        var rgba = context.resolveRGBA(color)
        rgba.w *= Float(opacity)
        let uniforms = EffectUniforms(
            primary: rgba,
            params0: SIMD4(Float(spacing), Float(strokeWidth), Float(dotRadius), 0),
            mode: pattern.rawValue,
        )
        return ShaderCatalog.aaPatternGrid.shader(uniforms)
    }
}

public struct SDFShapeComposer: ColorSurfaceEffect {
    public let cornerRadius: CGFloat
    public let morphSmoothness: CGFloat
    public let rimWidth: CGFloat
    public let secondaryCenter: UnitPoint
    public let secondaryRadius: CGFloat
    public let primaryColor: Color
    public let secondaryColor: Color

    public init(
        cornerRadius: CGFloat = 20,
        morphSmoothness: CGFloat = 18,
        rimWidth: CGFloat = 1.5,
        secondaryCenter: UnitPoint = UnitPoint(x: 0.72, y: 0.5),
        secondaryRadius: CGFloat = 36,
        primaryColor: Color = .accentColor,
        secondaryColor: Color = .cyan,
    ) {
        self.cornerRadius = max(0, cornerRadius)
        self.morphSmoothness = max(1, morphSmoothness)
        self.rimWidth = max(0.5, rimWidth)
        self.secondaryCenter = secondaryCenter
        self.secondaryRadius = max(8, secondaryRadius)
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
    }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let sec = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: secondaryCenter.x, y: secondaryCenter.y)
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(primaryColor),
            secondary: context.resolveRGBA(secondaryColor),
            params0: SIMD4(Float(cornerRadius), Float(morphSmoothness), Float(rimWidth), 0),
            params1: SIMD4(Float(sec.x), Float(sec.y), Float(secondaryRadius), 0),
        )
        return ShaderCatalog.sdfShapeComposer.shader(uniforms)
    }
}

public struct JumpFloodSDFOutlines: LayerSurfaceEffect {
    public let maxDistance: CGFloat
    public let strokeWidth: CGFloat
    public let color: Color

    public init(maxDistance: CGFloat = 8, strokeWidth: CGFloat = 2, color: Color = .accentColor) {
        self.maxDistance = min(max(maxDistance, 1), 24)
        self.strokeWidth = min(max(strokeWidth, 0.5), 8)
        self.color = color
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(color),
            params0: SIMD4(Float(maxDistance), Float(strokeWidth), 0, 0),
        )
        return (ShaderCatalog.jumpFloodOutline.shader(uniforms), CGSize(width: maxDistance, height: maxDistance))
    }
}

public struct ReactionDiffusionSim: ColorSurfaceEffect, ComputeEffect {
    public let scale: CGFloat
    public let feedRate: CGFloat
    public let killRate: CGFloat
    public let diffusionA: CGFloat
    public let diffusionB: CGFloat
    public let opacity: CGFloat
    public let primaryColor: Color
    public let secondaryColor: Color
    public let seed: UInt32

    public init(
        scale: CGFloat = 6,
        feedRate: CGFloat = 0.055,
        killRate: CGFloat = 0.062,
        diffusionA: CGFloat = 1.0,
        diffusionB: CGFloat = 0.5,
        opacity: CGFloat = 0.75,
        primaryColor: Color = .cyan,
        secondaryColor: Color = .black,
        seed: UInt32 = 15,
    ) {
        self.scale = max(2, scale)
        self.feedRate = min(max(feedRate, 0.01), 0.12)
        self.killRate = min(max(killRate, 0.03), 0.08)
        self.diffusionA = diffusionA
        self.diffusionB = diffusionB
        self.opacity = min(max(opacity, 0), 1)
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.seed = seed
    }

    public var requiresClock: Bool { true }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(primaryColor),
            secondary: context.resolveRGBA(secondaryColor),
            params0: SIMD4(Float(scale), Float(feedRate), Float(opacity), 0),
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.reactionDiffusionPattern.shader(uniforms)
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context _: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let uniforms = rasm_reaction_diffusion_uniforms(
            feed_rate: Float(feedRate),
            kill_rate: Float(killRate),
            diffusion_a: Float(diffusionA),
            diffusion_b: Float(diffusionB),
            delta_time: budget.isPaused ? 0 : 0.85,
            tint_shift: Float(opacity),
        )
        try EffectLibrary.dispatchCompute(
            functionName: "field_reaction_diffusion",
            label: "Effects.ReactionDiffusionSim",
            uniforms: uniforms,
            source: source,
            destination: destination,
            into: &graph,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ThemeBackdropEffect {
    public static func themeBackdrop(speed: CGFloat = 0.35, accentStrength: CGFloat = 0.45) -> ThemeBackdropEffect {
        ThemeBackdropEffect(speed: speed, accentStrength: accentStrength)
    }
}

extension SurfaceEffect where Self == WarpStarfieldAndNebula {
    public static func starfield(speed: CGFloat = 0.6, density: CGFloat = 36, nebulaMix: CGFloat = 0.35) -> WarpStarfieldAndNebula {
        WarpStarfieldAndNebula(speed: speed, density: density, nebulaMix: nebulaMix)
    }
}

extension SurfaceEffect where Self == VolumetricDepthFog {
    public static func depthFog(density: CGFloat = 0.9, scale: CGFloat = 3.5, fogColor: Color = .gray) -> VolumetricDepthFog {
        VolumetricDepthFog(density: density, scale: scale, fogColor: fogColor)
    }
}

extension SurfaceEffect where Self == MultiBasisNoiseField {
    public static func noiseField(_ basis: MultiBasisNoiseField.Basis = .gradient, scale: CGFloat = 6, opacity: CGFloat = 0.5) -> MultiBasisNoiseField {
        MultiBasisNoiseField(basis: basis, scale: scale, opacity: opacity)
    }
}

extension SurfaceEffect where Self == PlasmaAndVolumetricEnergy {
    public static func plasma(frequency: CGFloat = 6, speed: CGFloat = 1.4, intensity: CGFloat = 0.65) -> PlasmaAndVolumetricEnergy {
        PlasmaAndVolumetricEnergy(frequency: frequency, speed: speed, intensity: intensity)
    }
}

extension SurfaceEffect where Self == ProceduralLightningBolt {
    public static func lightning(start: UnitPoint = .topLeading, end: UnitPoint = .bottomTrailing, jitter: CGFloat = 0.12) -> ProceduralLightningBolt {
        ProceduralLightningBolt(start: start, end: end, jitter: jitter)
    }
}

extension SurfaceEffect where Self == AntiAliasedPatternsAndGrids {
    public static func patternGrid(_ pattern: AntiAliasedPatternsAndGrids.Pattern = .dots, spacing: CGFloat = 20, opacity: CGFloat = 0.25) -> AntiAliasedPatternsAndGrids {
        AntiAliasedPatternsAndGrids(pattern: pattern, spacing: spacing, opacity: opacity)
    }
}

extension SurfaceEffect where Self == SDFShapeComposer {
    public static func sdfComposer(
        cornerRadius: CGFloat = 20,
        morphSmoothness: CGFloat = 18,
        rimWidth: CGFloat = 1.5,
        primaryColor: Color = .accentColor,
        secondaryColor: Color = .cyan,
    ) -> SDFShapeComposer {
        SDFShapeComposer(
            cornerRadius: cornerRadius,
            morphSmoothness: morphSmoothness,
            rimWidth: rimWidth,
            primaryColor: primaryColor,
            secondaryColor: secondaryColor,
        )
    }
}

extension SurfaceEffect where Self == JumpFloodSDFOutlines {
    public static func jumpFloodOutline(maxDistance: CGFloat = 8, strokeWidth: CGFloat = 2, color: Color = .accentColor) -> JumpFloodSDFOutlines {
        JumpFloodSDFOutlines(maxDistance: maxDistance, strokeWidth: strokeWidth, color: color)
    }
}

extension SurfaceEffect where Self == ReactionDiffusionSim {
    public static func reactionDiffusion(scale: CGFloat = 6, feedRate: CGFloat = 0.055, opacity: CGFloat = 0.75) -> ReactionDiffusionSim {
        ReactionDiffusionSim(scale: scale, feedRate: feedRate, opacity: opacity)
    }
}
