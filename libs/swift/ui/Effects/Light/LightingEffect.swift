internal import Interface
public import CoreGraphics
public import Encoding
public import Rendering
@unsafe @preconcurrency public import Metal
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum LightingEffect: InlineSurfaceEffect, ComputeEffect {
    public struct LayerStyles: Equatable, Sendable {
        public struct Glow: Equatable, Sendable {
            public var radius: CGFloat
            public var opacity: CGFloat
            public var color: Color?

            public init(radius: CGFloat, opacity: CGFloat = 1, color: Color? = nil) {
                self.radius = radius
                self.opacity = opacity
                self.color = color
            }
        }

        public struct Shadow: Equatable, Sendable {
            public var blur: Glow
            public var offset: CGSize

            public init(blur: Glow, offset: CGSize) {
                self.blur = blur
                self.offset = offset
            }
        }

        public struct Stroke: Equatable, Sendable {
            public enum Position: Equatable, Sendable { case inside, center, outside }

            public var width: CGFloat
            public var position: Position
            public var color: Color?

            public init(width: CGFloat, position: Position = .center, color: Color? = nil) {
                self.width = width
                self.position = position
                self.color = color
            }
        }

        public struct Bevel: Equatable, Sendable {
            public var depth: CGFloat
            public var highlight: Color?
            public var shade: Color?

            public init(depth: CGFloat, highlight: Color? = nil, shade: Color? = nil) {
                self.depth = depth
                self.highlight = highlight
                self.shade = shade
            }
        }

        public enum InsetMode: Equatable, Sendable { case shadow, satin, shadowAndSatin }

        public var shadow: Shadow?
        public var inset: Shadow?
        public var insetMode: InsetMode
        public var outerGlow: Glow?
        public var innerGlow: Glow?
        public var stroke: Stroke?
        public var bevel: Bevel?

        public init(shadow: Shadow? = nil, inset: Shadow? = nil, insetMode: InsetMode = .shadow, outerGlow: Glow? = nil, innerGlow: Glow? = nil, stroke: Stroke? = nil, bevel: Bevel? = nil) {
            self.shadow = shadow
            self.inset = inset
            self.insetMode = insetMode
            self.outerGlow = outerGlow
            self.innerGlow = innerGlow
            self.stroke = stroke
            self.bevel = bevel
        }

        public static let glowing = Self(outerGlow: Glow(radius: 6, opacity: 0.65), innerGlow: Glow(radius: 6, opacity: 0.25))

        fileprivate func uniforms(in context: EffectContext, scale: Double, colorSpace: PixelColorSpace = .extendedLinearDisplayP3) -> LayerEffectUniforms {
            let flags: LayerEffectFlags = [
                shadow == nil ? [] : .dropShadow, inset == nil || insetMode == .satin ? [] : .innerShadow, inset == nil || insetMode == .shadow ? [] : .satin, outerGlow == nil ? [] : .outerGlow,
                innerGlow == nil ? [] : .innerGlow, stroke == nil ? [] : .stroke, bevel == nil ? [] : .bevel
            ]
            let strokePosition: StrokePosition =
                switch stroke?.position {
                case .inside: .inside
                case .outside: .outside
                case .center, nil: .center
                }
            let radius: (CGFloat?) -> Float = { value in Float(max(0, value ?? 0) * scale) }
            let vector: (CGSize?) -> SIMD2<Float> = { value in SIMD2(Float((value?.width ?? 0) * scale), Float((value?.height ?? 0) * scale)) }
            let color: (SIMD4<Float>) -> SIMD4<Float> = { EffectContext.convertLinearDisplayP3($0, to: colorSpace) }
            return LayerEffectUniforms(
                dropShadowColor: color(context.resolveColor(shadow?.blur.color, fallback: \.shadow, opacity: min(max(shadow?.blur.opacity ?? 0, 0), 1))),
                innerShadowColor: color(context.resolveColor(inset?.blur.color, fallback: \.shadow, opacity: min(max(inset?.blur.opacity ?? 0, 0), 1))),
                outerGlowColor: color(context.resolveColor(outerGlow?.color, fallback: \.accent, opacity: min(max(outerGlow?.opacity ?? 0, 0), 1))),
                innerGlowColor: color(context.resolveColor(innerGlow?.color, fallback: \.primaryInk, opacity: min(max(innerGlow?.opacity ?? 0, 0), 1))),
                strokeColor: stroke.map { style in color(context.resolveColor(style.color, fallback: \.border)) } ?? .zero,
                bevelHighlightColor: bevel.map { style in color(context.resolveColor(style.highlight, fallback: \.primaryInk)) } ?? .zero,
                bevelShadowColor: bevel.map { style in color(context.resolveColor(style.shade, fallback: \.shadow)) } ?? .zero, dropShadowOffset: vector(shadow?.offset),
                innerShadowOffset: vector(inset?.offset), dropShadowRadius: radius(shadow?.blur.radius), innerShadowRadius: radius(inset?.blur.radius), outerGlowRadius: radius(outerGlow?.radius),
                innerGlowRadius: radius(innerGlow?.radius), strokeWidth: radius(stroke?.width), bevelDepth: radius(bevel?.depth), strokePosition: strokePosition, flags: flags)
        }
    }

    case bloom(threshold: CGFloat = 0.72, intensity: CGFloat = 0.85, radius: CGFloat = 16, knee: CGFloat = 0.25, tint: Color? = nil)
    case lensFlare(lightOrigin: UnitPoint = UnitPoint(x: 0.25, y: 0.2), intensity: CGFloat = 0.75, streakScale: CGFloat = 1.0, primaryTint: Color? = nil, ghostTint: Color? = nil)
    case godRays(lightOrigin: UnitPoint = .top, density: CGFloat = 0.75, decay: CGFloat = 0.94, weight: CGFloat = 0.12, tint: Color? = nil)
    case rimLight(width: CGFloat = 4, angle: Angle = .degrees(-45), intensity: CGFloat = 0.85, color: Color? = nil)
    case layerStylesSDF(LayerStyles = .glowing)
    case backlitIconTile(cornerRadius: CGFloat = 14, glowFalloff: CGFloat = 10, glowStrength: CGFloat = 0.5, glowColor: Color? = nil, tileColor: Color? = nil)
    case ambientWash(primaryColor: Color? = nil, secondaryColor: Color? = nil, speed: CGFloat = 0.5, intensity: CGFloat = 0.25)
    case radianceCascades(reach: CGFloat = 32, intensity: CGFloat = 0.65, emissionThreshold: CGFloat = 0.55)
    case indirectLighting(radius: CGFloat = 14, aoStrength: CGFloat = 0.45, bounceStrength: CGFloat = 0.35)

    public var drivers: EffectDriver {
        switch self {
        case .ambientWash(_, _, let speed, _): speed > 0 ? .clock : []
        case .lensFlare: .hover
        case .bloom, .godRays, .rimLight, .layerStylesSDF, .backlitIconTile, .radianceCascades, .indirectLighting: []
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
        case .bloom(let threshold, let intensity, let radius, let knee, let tint):
            {
                let effectiveR = Float(min(max(radius, 1), 48)) * scale
                let uniforms = EffectUniforms.make(
                    primary: context.resolveColor(tint, fallback: \.primaryInk), params0: SIMD4(Float(min(max(threshold, 0), 2)), Float(max(0, intensity)), effectiveR, Float(max(0.1, knee))),
                    params1: SIMD4(Float(budget.maxBlurTaps + 4), 0, 0, 0))
                return .layer(EffectShaderID.physicalBloom.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(effectiveR), height: CGFloat(effectiveR)))
            }()
        case .lensFlare(let lightOrigin, let intensity, let streakScale, let primaryTint, let ghostTint):
            {
                let origin = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: lightOrigin.x, y: lightOrigin.y)
                let uniforms = EffectUniforms.make(
                    primary: context.resolveColor(primaryTint, fallback: \.primaryInk), secondary: context.resolveColor(ghostTint, fallback: \.accent),
                    params0: SIMD4(Float(origin.x), Float(origin.y), Float(max(0, intensity)), Float(max(0.1, streakScale))))
                return .color(EffectShaderID.proceduralLensFlare.shader(uniforms))
            }()
        case .godRays(let lightOrigin, let density, let decay, let weight, let tint):
            {
                let uniforms = EffectUniforms.make(
                    primary: context.resolveColor(tint, fallback: \.primaryInk),
                    params0: SIMD4(Float(lightOrigin.x), Float(lightOrigin.y), Float(min(max(density, 0.1), 1.5)), Float(min(max(decay, 0.75), 0.99))),
                    params1: SIMD4(Float(min(max(weight, 0), 0.4)) * scale, Float(budget.maxBlurTaps + 4), 0, 0))
                let reach = CGSize(
                    width: size.width * max(abs(lightOrigin.x), abs(1 - lightOrigin.x)) * CGFloat(uniforms.params0.z) * 1.125,
                    height: size.height * max(abs(lightOrigin.y), abs(1 - lightOrigin.y)) * CGFloat(uniforms.params0.z) * 1.125)
                return .layer(EffectShaderID.volumetricGodRays.shader(uniforms), maxSampleOffset: reach)
            }()
        case .rimLight(let width, let angle, let intensity, let color):
            {
                let w = Float(min(max(width, 1), 16)) * scale
                let uniforms = EffectUniforms.make(
                    primary: context.resolveColor(color, fallback: \.primaryInk), params0: SIMD4(w, Float(cos(angle.radians)), Float(sin(angle.radians)), Float(max(0, intensity))))
                return .layer(EffectShaderID.subjectRimLight.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(w), height: CGFloat(w)))
            }()
        case .layerStylesSDF(let styles):
            {
                let uniforms = styles.uniforms(in: context, scale: budget.sampleScale)
                let radius = max(uniforms.outerGlowRadius, uniforms.innerGlowRadius, uniforms.strokeWidth, uniforms.bevelDepth)
                let shadow = pointwiseMax(uniforms.dropShadowOffset, -uniforms.dropShadowOffset) + uniforms.dropShadowRadius
                let inset = pointwiseMax(uniforms.innerShadowOffset, -uniforms.innerShadowOffset) + uniforms.innerShadowRadius
                let reach = pointwiseMax(SIMD2(repeating: radius), pointwiseMax(shadow, inset))
                return EffectShaderID.layerStylesSDF.pass(EffectShaderID.layerStylesSDF.shader(uniforms), reach: SIMD2<Double>(reach))
            }()
        case .backlitIconTile(let cornerRadius, let glowFalloff, let glowStrength, let glowColor, let tileColor):
            {
                let uniforms = EffectUniforms.make(
                    primary: context.resolveColor(glowColor, fallback: \.accent), secondary: context.resolveColor(tileColor, fallback: \.canvas),
                    params0: SIMD4(Float(max(0, cornerRadius)), Float(max(2, glowFalloff)), Float(max(0, glowStrength)), 0))
                return .color(EffectShaderID.backlitIconTile.shader(uniforms))
            }()
        case .ambientWash(let primaryColor, let secondaryColor, let speed, let intensity):
            {
                let uniforms = EffectUniforms.make(
                    primary: context.resolveColor(primaryColor, fallback: \.accent), secondary: context.resolveColor(secondaryColor, fallback: \.surface),
                    params0: SIMD4(Float(max(0, speed)), Float(min(max(intensity, 0), 1)), 0, 0), time: Float(context.time))
                return .color(EffectShaderID.ambientWashMesh.shader(uniforms))
            }()
        case .radianceCascades(let reach, let intensity, let emissionThreshold):
            EffectShaderID.radianceCascadesGI.pass(SIMD4(min(max(reach, 4), 96) * budget.sampleScale, max(0, intensity), min(max(emissionThreshold, 0), 1.5), 0)) { parameters in
                SIMD2(repeating: parameters.x)
            }
        case .indirectLighting(let radius, let aoStrength, let bounceStrength):
            EffectShaderID.screenSpaceIndirectLighting.pass(SIMD4(min(max(radius, 2), 36) * budget.sampleScale, min(max(aoStrength, 0), 1), max(0, bounceStrength), 0)) { parameters in
                SIMD2(repeating: parameters.x)
            }
        }
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let label = "Effects.LayerStylesSDF"
        let styles =
            switch self {
            case .layerStylesSDF(let styles): styles
            default: throw DomainError<MetalPipelineReason>(subject: label, reason: .invalidPassUsage("Effect case has no compute path"))
            }
        let _: Void =
            switch source.width == destination.width && source.height == destination.height && source !== destination && source.device === destination.device {
            case true: ()
            case false: throw .init(subject: label, reason: .invalidPassUsage("EDT requires distinct, equal-sized textures on one Metal device"))
            }
        let width = source.width
        let height = source.height
        let device = destination.device
        let edtUniforms = EdtUniforms(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)
        let uniforms = styles.uniforms(in: context, scale: budget.sampleScale, colorSpace: context.destination)
        let session = ComputeEffectSession(device: device)
        let horizontal = try session.makeTexture(width: width, height: height, pixelFormat: .rg32Float, label: "\(label).EDT.Horizontal")
        let field = try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "\(label).EDT.Field")
        let localSites = 2048
        let siteBytes = MemoryLayout<SIMD2<UInt16>>.stride
        let (rowOverflow, columnOverflow) = (max(0, width - localSites) * height, max(0, height - localSites) * width)
        let overflowBytes = max(16, 2 * max(rowOverflow, columnOverflow) * siteBytes)
        let overflow = try session.makeBuffer(length: overflowBytes, options: .storageModePrivate, label: "\(label).Overflow")
        let edtAddress = try graph.scratch.allocate(edtUniforms).gpuAddress
        let layerAddress = try graph.scratch.allocate(uniforms).gpuAddress
        let rowPipeline = try EffectLibrary.computePipeline("edt_row_pass", device: device)
        let colPipeline = try EffectLibrary.computePipeline("edt_col_pass", device: device)
        let composite = try EffectLibrary.computePipeline("layer_effects_composite", device: device)
        let lineBuffers: [BufferBinding] = [.address(edtAddress), .buffer(overflow)]
        let rows = try graph.argumentTable(buffers: lineBuffers, textures: [horizontal, source])
        let columns = try graph.argumentTable(buffers: lineBuffers, textures: [field, horizontal])
        let finalTable = try graph.argumentTable(buffers: [.address(layerAddress)], textures: [destination, source, field])
        let usages = [PassResourceUsage(resource: source, access: .read(stages: .dispatch)), PassResourceUsage(resource: destination, access: .write(stages: .dispatch))]
        let threads = MTLSize(width: width, height: height, depth: 1)
        let threadgroup = MTLSize(width: 8, height: 8, depth: 1)
        try graph.computePass(label: label, usages: usages) { pass in
            [(rowPipeline, rows, width, height), (colPipeline, columns, height, width)].forEach { pipeline, table, length, lines in
                pass.setComputePipelineState(pipeline)
                pass.setArgumentTable(table)
                let memory = 2 * min(length, localSites) * siteBytes
                pass.setThreadgroupMemoryLength((memory + 15) / 16 * 16, atIndex: 0)
                pass.dispatchThreadgroups(MTLSize(width: lines, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            }
            pass.setComputePipelineState(composite)
            pass.setArgumentTable(finalTable)
            pass.dispatchThreads(threads, threadsPerThreadgroup: threadgroup)
        }
    }
}
