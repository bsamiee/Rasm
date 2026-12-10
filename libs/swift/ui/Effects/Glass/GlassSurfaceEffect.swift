public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import Motion
internal import ShaderABI
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ClearGlassSurface: LayerSurfaceEffect, ComputeEffect {
    public let cornerRadii: SIMD4<Float>
    public let continuousCorners: Bool
    public let tint: Color
    public let tintOpacity: CGFloat
    public let rimColor: Color
    public let rimOpacity: CGFloat
    public let feather: CGFloat
    public let bend: CGFloat
    public let dispersion: CGFloat
    public let frost: CGFloat
    public let rimWidth: CGFloat
    public let refractiveIndex: CGFloat
    public let specularStrength: CGFloat

    public init(
        cornerRadii: SIMD4<Float> = SIMD4(repeating: 18),
        continuousCorners: Bool = true,
        tint: Color = .white,
        tintOpacity: CGFloat = 0.08,
        rimColor: Color = .white,
        rimOpacity: CGFloat = 0.32,
        feather: CGFloat = 1.5,
        bend: CGFloat = 0.12,
        dispersion: CGFloat = 2.5,
        frost: CGFloat = 0.8,
        rimWidth: CGFloat = 1.25,
        refractiveIndex: CGFloat = 1.48,
        specularStrength: CGFloat = 0.24,
    ) {
        self.cornerRadii = cornerRadii
        self.continuousCorners = continuousCorners
        self.tint = tint
        self.tintOpacity = min(max(tintOpacity, 0), 1)
        self.rimColor = rimColor
        self.rimOpacity = min(max(rimOpacity, 0), 1)
        self.feather = max(0.5, feather)
        self.bend = bend
        self.dispersion = dispersion
        self.frost = max(0, frost)
        self.rimWidth = max(0, rimWidth)
        self.refractiveIndex = max(1, refractiveIndex)
        self.specularStrength = max(0, specularStrength)
    }

    public var degradesOnReduceTransparency: Bool { true }

    public func layerShader(in size: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = makeUniforms(size: size, context: context, budget: budget)
        let pad = CGFloat(abs(uniforms.bend) * Float(max(size.width, size.height)) * 0.5 + uniforms.dispersion + uniforms.frost)
        return (ShaderCatalog.clearGlassSurface.shader(uniforms), CGSize(width: pad, height: pad))
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let size = CGSize(width: destination.width, height: destination.height)
        let uniforms = makeUniforms(size: size, context: context, budget: budget)
        try EffectLibrary.dispatchCompute(
            functionName: "clear_glass_effect",
            label: "Effects.ClearGlassSurface",
            uniforms: uniforms,
            source: source,
            destination: destination,
            into: &graph,
        )
    }

    internal func makeUniforms(size: CGSize, context: EffectContext, budget: EffectBudget) -> rasm_clear_glass_uniforms {
        let scale = Float(budget.sampleScale)
        var tintRGBA = context.resolveRGBA(tint)
        tintRGBA.w *= Float(tintOpacity)
        var rimRGBA = context.resolveRGBA(rimColor)
        rimRGBA.w *= Float(rimOpacity)
        let hasCustomRadii = cornerRadii != .zero
        let defaultRadii = SIMD4<Float>(repeating: context.theme.cornerRadius)
        let effectiveRadii: SIMD4<Float> = hasCustomRadii ? cornerRadii : defaultRadii
        let halfW = Float(size.width) * 0.5
        let halfH = Float(size.height) * 0.5
        let boundsVec = SIMD4<Float>(halfW, halfH, halfW, halfH)
        let flagsValue: UInt32 = continuousCorners ? rasm_clear_glass_flags.continuous.rawValue : 0
        let effectiveFrost: Float = context.reduceTransparency ? 0 : Float(frost) * scale
        return rasm_clear_glass_uniforms(
            bounds: boundsVec,
            corner_radii: effectiveRadii,
            tint_color: tintRGBA,
            rim_color: rimRGBA,
            feather: Float(feather),
            bend: Float(bend) * scale,
            dispersion: Float(dispersion) * scale,
            frost: effectiveFrost,
            rim_width: Float(rimWidth),
            refractive_index: Float(refractiveIndex),
            flags: flagsValue,
            specular_strength: Float(specularStrength),
        )
    }
}

public struct PhysicalLiquidLens: LayerSurfaceEffect, ComputeEffect {
    public let cornerRadius: CGFloat
    public let thickness: CGFloat
    public let refractiveIndex: CGFloat
    public let dispersion: CGFloat
    public let fresnelStrength: CGFloat
    public let bandAngle: Angle
    public let bandWidth: CGFloat
    public let tint: Color
    public let tintOpacity: CGFloat
    public let rimColor: Color
    public let rimOpacity: CGFloat

    public init(
        cornerRadius: CGFloat = 22,
        thickness: CGFloat = 14,
        refractiveIndex: CGFloat = 1.52,
        dispersion: CGFloat = 1.2,
        fresnelStrength: CGFloat = 0.65,
        bandAngle: Angle = .degrees(35),
        bandWidth: CGFloat = 0.22,
        tint: Color = .white,
        tintOpacity: CGFloat = 0.06,
        rimColor: Color = .white,
        rimOpacity: CGFloat = 0.45,
    ) {
        self.cornerRadius = max(0, cornerRadius)
        self.thickness = max(0, thickness)
        self.refractiveIndex = max(1.0, refractiveIndex)
        self.dispersion = max(0, dispersion)
        self.fresnelStrength = max(0, fresnelStrength)
        self.bandAngle = bandAngle
        self.bandWidth = max(0.02, bandWidth)
        self.tint = tint
        self.tintOpacity = min(max(tintOpacity, 0), 1)
        self.rimColor = rimColor
        self.rimOpacity = min(max(rimOpacity, 0), 1)
    }

    public var degradesOnReduceTransparency: Bool { true }

    public func layerShader(in size: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = makeUniforms(size: size, context: context, budget: budget)
        let pad = CGFloat(uniforms.thickness * 12.0)
        return (ShaderCatalog.liquidLensSurface.shader(uniforms), CGSize(width: pad, height: pad))
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let size = CGSize(width: destination.width, height: destination.height)
        let uniforms = makeUniforms(size: size, context: context, budget: budget)
        try EffectLibrary.dispatchCompute(
            functionName: "liquid_lens_effect",
            label: "Effects.PhysicalLiquidLens",
            uniforms: uniforms,
            source: source,
            destination: destination,
            into: &graph,
        )
    }

    internal func makeUniforms(size: CGSize, context: EffectContext, budget: EffectBudget) -> rasm_liquid_lens_uniforms {
        var tintRGBA = context.resolveRGBA(tint)
        tintRGBA.w *= Float(tintOpacity)
        var rimRGBA = context.resolveRGBA(rimColor)
        rimRGBA.w *= Float(rimOpacity)
        let halfW = Float(size.width) * 0.5
        let halfH = Float(size.height) * 0.5
        let interaction = context.interaction
        let centerX = interaction.isActive ? Float(interaction.normalizedLocation.x) * Float(size.width) : halfW
        let centerY = interaction.isActive ? Float(interaction.normalizedLocation.y) * Float(size.height) : halfH
        let activeScale = Float(budget.sampleScale)
        return rasm_liquid_lens_uniforms(
            bounds: SIMD4(0, 0, Float(size.width), Float(size.height)),
            tint_color: tintRGBA,
            rim_color: rimRGBA,
            center: SIMD2(centerX, centerY),
            extent: SIMD2(halfW, halfH),
            corner_radius: Float(cornerRadius),
            thickness: Float(thickness) * activeScale,
            refractive_index: Float(refractiveIndex),
            dispersion: Float(dispersion) * activeScale,
            fresnel_strength: Float(fresnelStrength),
            band_angle: Float(bandAngle.radians),
            band_width: Float(bandWidth),
            flags: 0,
        )
    }
}

public struct GlassEnclosureBevel: LayerSurfaceEffect {
    public let cornerRadius: CGFloat
    public let bevelWidth: CGFloat
    public let keyStrength: CGFloat
    public let fillStrength: CGFloat
    public let tint: Color
    public let tintOpacity: CGFloat
    public let highlightColor: Color

    public init(
        cornerRadius: CGFloat = 18,
        bevelWidth: CGFloat = 2.5,
        keyStrength: CGFloat = 0.8,
        fillStrength: CGFloat = 0.35,
        tint: Color = .white,
        tintOpacity: CGFloat = 0.06,
        highlightColor: Color = .white,
    ) {
        self.cornerRadius = max(0, cornerRadius)
        self.bevelWidth = max(1, bevelWidth)
        self.keyStrength = max(0, keyStrength)
        self.fillStrength = max(0, fillStrength)
        self.tint = tint
        self.tintOpacity = min(max(tintOpacity, 0), 1)
        self.highlightColor = highlightColor
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        var tintRGBA = context.resolveRGBA(tint)
        tintRGBA.w *= Float(tintOpacity)
        let highlightRGBA = context.resolveRGBA(highlightColor)
        let uniforms = EffectUniforms(
            primary: tintRGBA,
            secondary: highlightRGBA,
            params0: SIMD4(Float(cornerRadius), Float(bevelWidth), Float(keyStrength), Float(fillStrength)),
        )
        return (ShaderCatalog.glassEnclosureBevel.shader(uniforms), CGSize(width: 2, height: 2))
    }
}

public struct GlassReliefSurface: LayerSurfaceEffect {
    public let depth: CGFloat
    public let smoothness: CGFloat
    public let lightAngle: Angle
    public let highlightColor: Color
    public let highlightOpacity: CGFloat

    public init(
        depth: CGFloat = 4,
        smoothness: CGFloat = 1.5,
        lightAngle: Angle = .degrees(-45),
        highlightColor: Color = .white,
        highlightOpacity: CGFloat = 0.4,
    ) {
        self.depth = min(max(depth, 0), 12)
        self.smoothness = min(max(smoothness, 0.5), 4.0)
        self.lightAngle = lightAngle
        self.highlightColor = highlightColor
        self.highlightOpacity = min(max(highlightOpacity, 0), 1)
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        var highlightRGBA = context.resolveRGBA(highlightColor)
        highlightRGBA.w *= Float(highlightOpacity)
        let effectiveDepth = Float(depth) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            primary: highlightRGBA,
            params0: SIMD4(effectiveDepth, Float(smoothness), Float(lightAngle.radians), 0),
        )
        let pad = CGFloat(effectiveDepth + Float(smoothness))
        return (ShaderCatalog.glassReliefSurface.shader(uniforms), CGSize(width: pad, height: pad))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ClearGlassSurface {
    public static func clearGlass(
        cornerRadii: SIMD4<Float> = SIMD4(repeating: 18),
        bend: CGFloat = 0.12,
        dispersion: CGFloat = 2.5,
        frost: CGFloat = 0.8,
    ) -> ClearGlassSurface {
        ClearGlassSurface(cornerRadii: cornerRadii, bend: bend, dispersion: dispersion, frost: frost)
    }
}

extension SurfaceEffect where Self == PhysicalLiquidLens {
    public static func liquidLens(
        cornerRadius: CGFloat = 22,
        thickness: CGFloat = 14,
        refractiveIndex: CGFloat = 1.52,
        dispersion: CGFloat = 1.2,
    ) -> PhysicalLiquidLens {
        PhysicalLiquidLens(cornerRadius: cornerRadius, thickness: thickness, refractiveIndex: refractiveIndex, dispersion: dispersion)
    }
}

extension SurfaceEffect where Self == GlassEnclosureBevel {
    public static func glassEnclosureBevel(cornerRadius: CGFloat = 18, bevelWidth: CGFloat = 2.5) -> GlassEnclosureBevel {
        GlassEnclosureBevel(cornerRadius: cornerRadius, bevelWidth: bevelWidth)
    }
}

extension SurfaceEffect where Self == GlassReliefSurface {
    public static func glassReliefSurface(depth: CGFloat = 4, smoothness: CGFloat = 1.5) -> GlassReliefSurface {
        GlassReliefSurface(depth: depth, smoothness: smoothness)
    }
}
