internal import Appearance
public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum GlassEffect: InlineSurfaceEffect, ComputeEffect {
    case clearGlass(
        cornerRadii: SIMD4<Float> = SIMD4(repeating: 18),
        continuousCorners: Bool = true,
        tint: Color? = nil,
        tintOpacity: CGFloat = 0.08,
        rimColor: Color? = nil,
        rimOpacity: CGFloat = 0.32,
        feather: CGFloat = 1.5,
        bend: CGFloat = 0.12,
        dispersion: CGFloat = 2.5,
        frost: CGFloat = 0.8,
        rimWidth: CGFloat = 1.25,
        refractiveIndex: CGFloat = 1.48,
        specularStrength: CGFloat = 0.24,
    )
    case liquidLens(
        cornerRadius: CGFloat = 22,
        thickness: CGFloat = 14,
        refractiveIndex: CGFloat = 1.52,
        dispersion: CGFloat = 1.2,
        fresnelStrength: CGFloat = 0.65,
        bandAngle: Angle = .degrees(35),
        bandWidth: CGFloat = 0.22,
        tint: Color? = nil,
        tintOpacity: CGFloat = 0.06,
        rimColor: Color? = nil,
        rimOpacity: CGFloat = 0.45,
    )
    case enclosureBevel(
        cornerRadius: CGFloat = 18,
        bevelWidth: CGFloat = 2.5,
        keyStrength: CGFloat = 0.8,
        fillStrength: CGFloat = 0.35,
        tint: Color? = nil,
        tintOpacity: CGFloat = 0.06,
        highlightColor: Color? = nil,
    )
    case reliefSurface(
        depth: CGFloat = 4,
        smoothness: CGFloat = 1.5,
        lightAngle: Angle = .degrees(-45),
        highlightColor: Color? = nil,
        highlightOpacity: CGFloat = 0.4,
    )

    public var degradesOnReduceTransparency: Bool {
        switch self {
            case .clearGlass, .liquidLens: true
            case .enclosureBevel, .reliefSurface: false
        }
    }

    internal func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        switch self {
            case .clearGlass:
                let uniforms = makeClearGlassUniforms(size: size, context: context, budget: budget)
                let frostReach = uniforms.frost > 0 ? 1.5 * (uniforms.frost + 1) : 0
                let pad = CGFloat(abs(uniforms.bend) * Float(max(size.width, size.height)) * 0.5 + abs(uniforms.dispersion) + frostReach)
                return .layer(EffectShaderID.clearGlassSurface.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
            case .liquidLens:
                let uniforms = makeLiquidLensUniforms(size: size, context: context, budget: budget)
                let pad = CGFloat(uniforms.thickness * 12.0)
                return .layer(EffectShaderID.liquidLensSurface.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
            case .enclosureBevel(let cornerRadius, let bevelWidth, let keyStrength, let fillStrength, let tint, let tintOpacity, let highlightColor):
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)),
                    secondary: context.resolveColor(highlightColor, fallback: \.primaryInk),
                    params0: SIMD4(Float(max(0, cornerRadius)), Float(max(1, bevelWidth)), Float(max(0, keyStrength)), Float(max(0, fillStrength))),
                )
                return .layer(EffectShaderID.glassEnclosureBevel.shader(uniforms), maxSampleOffset: CGSize(width: 2, height: 2))
            case .reliefSurface(let depth, let smoothness, let lightAngle, let highlightColor, let highlightOpacity):
                let clampedDepth = Float(min(max(depth, 0), 12)) * Float(budget.sampleScale)
                let clampedSmooth = Float(min(max(smoothness, 0.5), 4.0))
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(highlightColor, fallback: \.primaryInk, opacity: min(max(highlightOpacity, 0), 1)),
                    params0: SIMD4(clampedDepth, clampedSmooth, Float(lightAngle.radians), 0),
                )
                let pad = CGFloat(clampedDepth + clampedSmooth)
                return .layer(EffectShaderID.glassReliefSurface.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
        }
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        guard source.width == destination.width, source.height == destination.height, source !== destination else {
            throw MetalPipelineError(subject: "Effects.GlassEffect", reason: .invalidPassUsage("Glass requires distinct, equal-sized source and destination textures"))
        }
        let size = CGSize(width: destination.width, height: destination.height)
        switch self {
            case .clearGlass:
                let uniforms = makeClearGlassUniforms(size: size, context: context, budget: budget)
                let backdrop = try frostBackdrop(source: source, radius: uniforms.frost, into: &graph)
                try EffectLibrary.dispatchCompute(
                    functionName: "clear_glass_effect",
                    label: "Effects.ClearGlassSurface",
                    uniforms: uniforms,
                    source: backdrop,
                    destination: destination,
                    into: &graph,
                )
            case .liquidLens:
                try EffectLibrary.dispatchCompute(
                    functionName: "liquid_lens_effect",
                    label: "Effects.PhysicalLiquidLens",
                    uniforms: makeLiquidLensUniforms(size: size, context: context, budget: budget),
                    source: source,
                    destination: destination,
                    into: &graph,
                )
            case .enclosureBevel, .reliefSurface:
                throw MetalPipelineError(subject: "Effects.GlassEffect", reason: .invalidPassUsage("Effect case has no compute path"))
        }
    }

    private func frostBackdrop(source: any MTLTexture, radius: Float, into graph: inout PassGraph) throws(MetalPipelineError) -> any MTLTexture {
        let availableLevels = Int.bitWidth - max(source.width, source.height).leadingZeroBitCount
        let levelCount = 1 + Int(min(Float(availableLevels - 1), ceil(log2(max(radius, 1)))))
        guard levelCount > 1 else { return source }
        let device = source.device
        let label = "Effects.GlassFrost"
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: source.pixelFormat, width: source.width, height: source.height, mipmapped: true)
        descriptor.mipmapLevelCount = levelCount
        descriptor.usage = [.shaderRead, .shaderWrite, .pixelFormatView]
        descriptor.storageMode = .private
        guard let pyramid = device.makeTexture(descriptor: descriptor) else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("Frost pyramid texture"))
        }
        let views = try (0..<levelCount).map { level throws(MetalPipelineError) in
            guard let view = pyramid.makeTextureView(pixelFormat: pyramid.pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1) else {
                throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("Frost mip \(level)"))
            }
            return view
        }
        let uniforms = rasm_blur_uniforms(direction: .zero, radius: 1, sigma: 0, tap_count: 0, flags: .no_karis)
        let address = try graph.scratch.allocate(uniforms).gpuAddress
        let pipeline = try EffectLibrary.cachedComputePipeline(functionName: "blur_kawase_downsample", subject: label, device: device)
        let tables = try zip(views, views.dropFirst()).map { input, output throws(MetalPipelineError) in
            let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: 2))
            let writer = ArgumentTableWriter(table: table)
            writer.setAddress(address, at: 0)
            writer.setTexture(output, at: 0, residency: &graph.residency)
            writer.setTexture(input, at: 1, residency: &graph.residency)
            return table
        }
        graph.residency.retain(pyramid)
        try graph.computePass(
            label: label,
            usages: [
                PassResourceUsage(resource: ResourceID(source), access: .read(stages: .blit)),
                PassResourceUsage(resource: ResourceID(pyramid), access: .write(stages: [.blit, .dispatch])),
            ],
        ) { scope in
            scope.copy(from: source, to: views[0])
            scope.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch)
            scope.setComputePipelineState(pipeline)
            for (table, view) in zip(tables, views.dropFirst()) {
                scope.setArgumentTable(table)
                scope.dispatchThreads(MTLSize(width: view.width, height: view.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                scope.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            }
        }
        return pyramid
    }

    internal func makeClearGlassUniforms(size: CGSize, context: EffectContext, budget: EffectBudget) -> rasm_clear_glass_uniforms {
        guard
            case .clearGlass(
                let cornerRadii,
                let continuousCorners,
                let tint,
                let tintOpacity,
                let rimColor,
                let rimOpacity,
                let feather,
                let bend,
                let dispersion,
                let frost,
                let rimWidth,
                let refractiveIndex,
                let specularStrength,
            ) = self
        else {
            return rasm_clear_glass_uniforms()
        }
        let scale = Float(budget.sampleScale)
        let bounds = SIMD4<Float>(0, 0, Float(size.width), Float(size.height))
        let effectiveRadii = cornerRadii != .zero ? cornerRadii : SIMD4<Float>(repeating: context.theme.cornerRadius)
        let tintRGBA = context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1))
        let rimRGBA = context.resolveColor(rimColor, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))
        let frostAmount: Float = context.reduceTransparency ? 0 : Float(max(0, frost)) * scale
        let glassFlags: rasm_clear_glass_flags = continuousCorners ? .continuous : []
        return rasm_clear_glass_uniforms(
            bounds: bounds,
            corner_radii: effectiveRadii,
            tint_color: tintRGBA,
            rim_color: rimRGBA,
            feather: Float(max(0.5, feather)),
            bend: Float(bend) * scale,
            dispersion: Float(dispersion) * scale,
            frost: frostAmount,
            rim_width: Float(max(0, rimWidth)),
            refractive_index: Float(max(1, refractiveIndex)),
            flags: glassFlags,
            specular_strength: Float(max(0, specularStrength)),
        )
    }

    internal func makeLiquidLensUniforms(size: CGSize, context: EffectContext, budget: EffectBudget) -> rasm_liquid_lens_uniforms {
        guard
            case .liquidLens(
                let cornerRadius,
                let thickness,
                let refractiveIndex,
                let dispersion,
                let fresnelStrength,
                let bandAngle,
                let bandWidth,
                let tint,
                let tintOpacity,
                let rimColor,
                let rimOpacity,
            ) = self
        else {
            return rasm_liquid_lens_uniforms()
        }
        let halfW = Float(size.width) * 0.5
        let halfH = Float(size.height) * 0.5
        let interaction = context.interaction
        let centerX = interaction.isActive ? Float(interaction.normalizedLocation.x) * Float(size.width) : halfW
        let centerY = interaction.isActive ? Float(interaction.normalizedLocation.y) * Float(size.height) : halfH
        let scale = Float(budget.sampleScale)
        let tintRGBA = context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1))
        let rimRGBA = context.resolveColor(rimColor, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))
        let boundsVec = SIMD4<Float>(0, 0, Float(size.width), Float(size.height))
        let centerVec = SIMD2<Float>(centerX, centerY)
        let extentVec = SIMD2<Float>(halfW, halfH)
        let radiusValue = Float(max(0, cornerRadius))
        let thicknessValue = Float(max(0, thickness)) * scale
        let iorValue = Float(max(1.0, refractiveIndex))
        let dispersionValue = Float(max(0, dispersion)) * scale
        let fresnelValue = Float(max(0, fresnelStrength))
        let bandAngleValue = Float(bandAngle.radians)
        let bandWidthValue = Float(max(0.02, bandWidth))
        return rasm_liquid_lens_uniforms(
            bounds: boundsVec,
            tint_color: tintRGBA,
            rim_color: rimRGBA,
            center: centerVec,
            extent: extentVec,
            corner_radius: radiusValue,
            thickness: thicknessValue,
            refractive_index: iorValue,
            dispersion: dispersionValue,
            fresnel_strength: fresnelValue,
            band_angle: bandAngleValue,
            band_width: bandWidthValue,
            flags: [],
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == GlassEffect {
    public static func glass(_ effect: GlassEffect) -> GlassEffect { effect }
}
