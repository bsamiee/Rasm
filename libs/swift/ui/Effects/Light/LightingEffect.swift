internal import Appearance
public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum LightingEffect: InlineSurfaceEffect, ComputeEffect {
    case bloom(threshold: CGFloat = 0.72, intensity: CGFloat = 0.85, radius: CGFloat = 16, knee: CGFloat = 0.25, tint: Color? = nil)
    case lensFlare(lightOrigin: UnitPoint = UnitPoint(x: 0.25, y: 0.2), intensity: CGFloat = 0.75, streakScale: CGFloat = 1.0, primaryTint: Color? = nil, ghostTint: Color? = nil)
    case godRays(lightOrigin: UnitPoint = .top, density: CGFloat = 0.75, decay: CGFloat = 0.94, weight: CGFloat = 0.12, tint: Color? = nil)
    case rimLight(width: CGFloat = 4, angle: Angle = .degrees(-45), intensity: CGFloat = 0.85, color: Color? = nil)
    case layerStylesSDF(glowRadius: CGFloat = 6, outerGlowStrength: CGFloat = 0.65, innerGlowStrength: CGFloat = 0.25, outerGlowColor: Color? = nil, innerGlowColor: Color? = nil)
    case backlitIconTile(cornerRadius: CGFloat = 14, glowFalloff: CGFloat = 10, glowStrength: CGFloat = 0.5, glowColor: Color? = nil, tileColor: Color? = nil)
    case ambientWash(primaryColor: Color? = nil, secondaryColor: Color? = nil, speed: CGFloat = 0.5, intensity: CGFloat = 0.25)
    case radianceCascades(reach: CGFloat = 32, intensity: CGFloat = 0.65, emissionThreshold: CGFloat = 0.55)
    case indirectLighting(radius: CGFloat = 14, aoStrength: CGFloat = 0.45, bounceStrength: CGFloat = 0.35)

    public var requiresClock: Bool {
        switch self {
            case .ambientWash(_, _, let speed, _): speed > 0
            case .bloom, .lensFlare, .godRays, .rimLight, .layerStylesSDF, .backlitIconTile, .radianceCascades, .indirectLighting: false
        }
    }

    internal func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
            case .bloom(let threshold, let intensity, let radius, let knee, let tint):
                {
                    let effectiveR = Float(min(max(radius, 1), 48)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(tint, fallback: \.primaryInk),
                        params0: SIMD4(Float(min(max(threshold, 0), 2)), Float(max(0, intensity)), effectiveR, Float(max(0.1, knee))),
                    )
                    return .layer(EffectShaderID.physicalBloom.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(effectiveR), height: CGFloat(effectiveR)))
                }()
            case .lensFlare(let lightOrigin, let intensity, let streakScale, let primaryTint, let ghostTint):
                {
                    let origin = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: lightOrigin.x, y: lightOrigin.y)
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(primaryTint, fallback: \.primaryInk),
                        secondary: context.resolveColor(ghostTint, fallback: \.accent),
                        params0: SIMD4(Float(origin.x), Float(origin.y), Float(max(0, intensity)), Float(max(0.1, streakScale))),
                    )
                    return EffectShaderID.proceduralLensFlare.inlinePass(EffectShaderID.proceduralLensFlare.shader(uniforms))
                }()
            case .godRays(let lightOrigin, let density, let decay, let weight, let tint):
                {
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(tint, fallback: \.primaryInk),
                        params0: SIMD4(Float(lightOrigin.x), Float(lightOrigin.y), Float(min(max(density, 0.1), 1.5)), Float(min(max(decay, 0.75), 0.99))),
                        params1: SIMD4(Float(min(max(weight, 0), 0.4)) * scale, 0, 0, 0),
                    )
                    return .layer(EffectShaderID.volumetricGodRays.shader(uniforms), maxSampleOffset: CGSize(width: size.width * 0.5, height: size.height * 0.5))
                }()
            case .rimLight(let width, let angle, let intensity, let color):
                {
                    let w = Float(min(max(width, 1), 16)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(color, fallback: \.primaryInk),
                        params0: SIMD4(w, Float(cos(angle.radians)), Float(sin(angle.radians)), Float(max(0, intensity))),
                    )
                    return .layer(EffectShaderID.subjectRimLight.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(w), height: CGFloat(w)))
                }()
            case .layerStylesSDF(let glowRadius, let outerStrength, let innerStrength, let outerColor, let innerColor):
                {
                    let r = Float(min(max(glowRadius, 1), 18))
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(outerColor, fallback: \.accent),
                        secondary: context.resolveColor(innerColor, fallback: \.primaryInk),
                        params0: SIMD4(r, Float(max(0, outerStrength)), Float(max(0, innerStrength)), 0),
                    )
                    return .layer(EffectShaderID.layerStylesSDF.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(r), height: CGFloat(r)))
                }()
            case .backlitIconTile(let cornerRadius, let glowFalloff, let glowStrength, let glowColor, let tileColor):
                {
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(glowColor, fallback: \.accent),
                        secondary: context.resolveColor(tileColor, fallback: \.canvas),
                        params0: SIMD4(Float(max(0, cornerRadius)), Float(max(2, glowFalloff)), Float(max(0, glowStrength)), 0),
                    )
                    return EffectShaderID.backlitIconTile.inlinePass(EffectShaderID.backlitIconTile.shader(uniforms))
                }()
            case .ambientWash(let primaryColor, let secondaryColor, let speed, let intensity):
                {
                    let uniforms = rasm_effect_uniforms.make(
                        primary: context.resolveColor(primaryColor, fallback: \.accent),
                        secondary: context.resolveColor(secondaryColor, fallback: \.surface),
                        params0: SIMD4(Float(max(0, speed)), Float(min(max(intensity, 0), 1)), 0, 0),
                        time: Float(context.time),
                    )
                    return .color(EffectShaderID.ambientWashMesh.shader(uniforms))
                }()
            case .radianceCascades(let reach, let intensity, let emissionThreshold):
                EffectShaderID.radianceCascadesGI.scaledPass(
                    scale: min(max(reach, 4), 96),
                    budget: budget,
                    p1: max(0, intensity),
                    p2: min(max(emissionThreshold, 0), 1.5),
                )
            case .indirectLighting(let radius, let aoStrength, let bounceStrength):
                EffectShaderID.screenSpaceIndirectLighting.scaledPass(
                    scale: min(max(radius, 2), 36),
                    budget: budget,
                    p1: min(max(aoStrength, 0), 1),
                    p2: max(0, bounceStrength),
                )
        }
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget _: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        guard case .layerStylesSDF(let glowRadius, let outerStrength, let innerStrength, let outerColor, let innerColor) = self else {
            throw MetalPipelineError(subject: "Effects.LightingEffect", reason: .invalidPassUsage("Effect case has no compute path"))
        }
        guard source.width == destination.width, source.height == destination.height,
            source !== destination
        else {
            throw MetalPipelineError(subject: "Effects.LayerStylesSDF", reason: .invalidPassUsage("EDT requires distinct, equal-sized source and destination textures"))
        }
        let width = source.width
        let height = source.height
        let device = destination.device
        let label = "Effects.LayerStylesSDF"
        let radius = Float(max(0, glowRadius))
        let edtUniforms = rasm_edt_uniforms(width: UInt32(width), height: UInt32(height), alpha_threshold: 0.5, invert_mask: 0)
        let uniforms = rasm_layer_effect_uniforms(
            drop_shadow_color: .zero,
            inner_shadow_color: .zero,
            outer_glow_color: context.resolveColor(outerColor, fallback: \.accent, opacity: min(max(outerStrength, 0), 1)),
            inner_glow_color: context.resolveColor(innerColor, fallback: \.primaryInk, opacity: min(max(innerStrength, 0), 1)),
            stroke_color: .zero,
            bevel_highlight_color: .zero,
            bevel_shadow_color: .zero,
            drop_shadow_offset: .zero,
            inner_shadow_offset: .zero,
            drop_shadow_radius: 0,
            inner_shadow_radius: 0,
            outer_glow_radius: radius,
            inner_glow_radius: radius,
            stroke_width: 0,
            bevel_depth: 0,
            stroke_position: .center,
            flags: [.outer_glow, .inner_glow],
        )
        let textures = try [MTLPixelFormat.rg32Float, .rg32Float, .rgba32Float].enumerated().map { index, format throws(MetalPipelineError) in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("EDT texture \(index)"))
            }
            return texture
        }
        let localSites = 2048
        let siteBytes = MemoryLayout<SIMD2<UInt16>>.stride
        let (rowOverflow, columnOverflow) = (max(0, width - localSites) * height, max(0, height - localSites) * width)
        let overflowBytes = max(16, 2 * max(rowOverflow, columnOverflow) * siteBytes)
        guard let overflow = device.makeBuffer(length: overflowBytes, options: .storageModePrivate) else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("EDT overflow buffer (\(overflowBytes) bytes)"))
        }
        let edtAddress = try graph.scratch.allocate(edtUniforms).gpuAddress
        let layerAddress = try graph.scratch.allocate(uniforms).gpuAddress
        let initPipeline = try EffectLibrary.cachedComputePipeline(functionName: "edt_init_alpha", subject: label, device: device)
        let rowPipeline = try EffectLibrary.cachedComputePipeline(functionName: "edt_row_pass", subject: label, device: device)
        let colPipeline = try EffectLibrary.cachedComputePipeline(functionName: "edt_col_pass", subject: label, device: device)
        let composite = try EffectLibrary.cachedComputePipeline(functionName: "layer_effects_composite", subject: label, device: device)
        let steps: [(output: any MTLTexture, input: any MTLTexture, linePass: Bool)] = [
            (textures[0], source, false), (textures[1], textures[0], true), (textures[2], textures[1], true),
        ]
        let tables = try steps.map { step throws(MetalPipelineError) in
            let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: step.linePass ? 2 : 1, textures: 2))
            let writer = ArgumentTableWriter(table: table)
            writer.setAddress(edtAddress, at: 0)
            writer.setTexture(step.output, at: 0, residency: &graph.residency)
            writer.setTexture(step.input, at: 1, residency: &graph.residency)
            if step.linePass { writer.setBuffer(overflow, at: 1, residency: &graph.residency) }
            return table
        }
        let finalTable = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: 3))
        let finalWriter = ArgumentTableWriter(table: finalTable)
        finalWriter.setAddress(layerAddress, at: 0)
        finalWriter.setTexture(destination, at: 0, residency: &graph.residency)
        finalWriter.setTexture(source, at: 1, residency: &graph.residency)
        finalWriter.setTexture(textures[2], at: 2, residency: &graph.residency)
        let usages = [
            PassResourceUsage(resource: EffectLibrary.resourceID(for: source), access: .read(stages: .dispatch)),
            PassResourceUsage(resource: EffectLibrary.resourceID(for: destination), access: .write(stages: .dispatch)),
        ]
        let threads = MTLSize(width: width, height: height, depth: 1)
        let threadgroup = MTLSize(width: 8, height: 8, depth: 1)
        try graph.computePass(label: label, usages: usages) { pass in
            pass.setComputePipelineState(initPipeline)
            pass.setArgumentTable(tables[0])
            pass.dispatchThreads(threads, threadsPerThreadgroup: threadgroup)
            for (pipeline, table, length, lines) in [(rowPipeline, tables[1], width, height), (colPipeline, tables[2], height, width)] {
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
                pass.setComputePipelineState(pipeline)
                pass.setArgumentTable(table)
                let memory = 2 * min(length, localSites) * siteBytes
                pass.setThreadgroupMemoryLength((memory + 15) / 16 * 16, atIndex: 0)
                pass.dispatchThreadgroups(
                    MTLSize(width: lines, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1),
                )
            }
            pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            pass.setComputePipelineState(composite)
            pass.setArgumentTable(finalTable)
            pass.dispatchThreads(threads, threadsPerThreadgroup: threadgroup)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LightingEffect {
    public static func lighting(_ effect: LightingEffect) -> LightingEffect { effect }
}
