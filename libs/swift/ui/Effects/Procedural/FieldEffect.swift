internal import Interface
public import CoreGraphics
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum FieldEffect: InlineSurfaceEffect, ComputeEffect {
    public enum NoiseBasis: UInt32, Hashable, CaseIterable, Sendable {
        case gradient = 0
        case voronoi = 1
        case wave = 2
    }

    public enum GridPattern: UInt32, Hashable, CaseIterable, Sendable {
        case grid = 0
        case dots = 1
        case checker = 2
    }

    case themeBackdrop(speed: CGFloat = 0.35, accentStrength: CGFloat = 0.45, seed: UInt32 = 1)
    case starfield(speed: CGFloat = 0.6, density: CGFloat = 36, nebulaMix: CGFloat = 0.35, starColor: Color? = nil, nebulaColor: Color? = nil, seed: UInt32 = 42)
    case depthFog(density: CGFloat = 0.9, scale: CGFloat = 3.5, speed: CGFloat = 0.25, fogColor: Color? = nil, seed: UInt32 = 5)
    case noiseField(basis: NoiseBasis = .gradient, scale: CGFloat = 6, speed: CGFloat = 0.2, opacity: CGFloat = 0.5, primaryColor: Color? = nil, secondaryColor: Color? = nil, seed: UInt32 = 9)
    case plasma(frequency: CGFloat = 6, speed: CGFloat = 1.4, intensity: CGFloat = 0.65, primaryColor: Color? = nil, secondaryColor: Color? = nil)
    case lightning(
        start: UnitPoint = .topLeading, end: UnitPoint = .bottomTrailing, jitter: CGFloat = 0.12, thickness: CGFloat = 0.012, coreColor: Color? = nil, glowColor: Color? = nil, seed: UInt32 = 31)
    case patternGrid(pattern: GridPattern = .dots, spacing: CGFloat = 20, strokeWidth: CGFloat = 1, dotRadius: CGFloat = 1.0, color: Color? = nil, opacity: CGFloat = 0.25)
    case sdfComposer(
        cornerRadius: CGFloat = 20, morphSmoothness: CGFloat = 18, rimWidth: CGFloat = 1.5, secondaryCenter: UnitPoint = UnitPoint(x: 0.72, y: 0.5), secondaryRadius: CGFloat = 36,
        primaryColor: Color? = nil, secondaryColor: Color? = nil)
    case jumpFloodOutline(maxDistance: CGFloat = 8, strokeWidth: CGFloat = 2, color: Color? = nil)
    case reactionDiffusion(
        scale: CGFloat = 6, feedRate: CGFloat = 0.055, killRate: CGFloat = 0.062, diffusionA: CGFloat = 1.0, diffusionB: CGFloat = 0.5, opacity: CGFloat = 0.75, primaryColor: Color? = nil,
        secondaryColor: Color? = nil, seed: UInt32 = 15)

    public var drivers: EffectDriver {
        switch self {
        case .themeBackdrop(let speed, _, _): speed > 0 ? .clock : []
        case .starfield(let speed, _, _, _, _, _), .depthFog(_, _, let speed, _, _), .noiseField(_, _, let speed, _, _, _, _), .plasma(_, let speed, _, _, _): speed != 0 ? .clock : []
        case .lightning, .reactionDiffusion: .clock
        case .sdfComposer: .hover
        case .patternGrid, .jumpFloodOutline: []
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        switch self {
        case .themeBackdrop(let speed, let accentStrength, let seed):
            let uniforms = EffectUniforms.make(
                primary: context.theme.accent, secondary: context.theme.canvas, params0: SIMD4(Float(max(0, speed)), Float(min(max(accentStrength, 0), 1)), 0, 0), seed: seed, time: Float(context.time)
            )
            return .color(EffectShaderID.themeBackdrop.shader(uniforms))
        case .starfield(let speed, let density, let nebulaMix, let starColor, let nebulaColor, let seed):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(starColor, fallback: \.primaryInk), secondary: context.resolveColor(nebulaColor, fallback: \.accent),
                params0: SIMD4(Float(speed), Float(min(max(density, 8), 128)), Float(min(max(nebulaMix, 0), 1)), 0), seed: seed, time: Float(context.time))
            return .color(EffectShaderID.warpStarfieldNebula.shader(uniforms))
        case .depthFog(let density, let scale, let speed, let fogColor, let seed):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(fogColor, fallback: \.mutedInk), params0: SIMD4(Float(min(max(density, 0), 3)), Float(max(0.5, scale)), Float(speed), 0), seed: seed,
                time: Float(context.time))
            return .color(EffectShaderID.volumetricDepthFog.shader(uniforms))
        case .noiseField(let basis, let scale, let speed, let opacity, let primaryColor, let secondaryColor, let seed):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(primaryColor, fallback: \.primaryInk), secondary: context.resolveColor(secondaryColor, fallback: \.canvas),
                params0: SIMD4(Float(max(1, scale)), Float(speed), Float(min(max(opacity, 0), 1)), 0), mode: basis.rawValue, seed: seed, time: Float(context.time))
            return .color(EffectShaderID.multiBasisNoiseField.shader(uniforms))
        case .plasma(let frequency, let speed, let intensity, let primaryColor, let secondaryColor):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(primaryColor, fallback: \.accent), secondary: context.resolveColor(secondaryColor, fallback: \.selection),
                params0: SIMD4(Float(max(1, frequency)), Float(speed), Float(min(max(intensity, 0), 1)), 0), time: Float(context.time))
            return .color(EffectShaderID.plasmaEnergyField.shader(uniforms))
        case .lightning(let start, let end, let jitter, let thickness, let coreColor, let glowColor, let seed):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(coreColor, fallback: \.primaryInk), secondary: context.resolveColor(glowColor, fallback: \.accent),
                params0: SIMD4(Float(start.x), Float(start.y), Float(end.x), Float(end.y)), params1: SIMD4(Float(max(0, jitter)), Float(max(0.004, thickness)), 0, 0), seed: seed,
                time: Float(context.time))
            return .color(EffectShaderID.proceduralLightningBolt.shader(uniforms))
        case .patternGrid(let pattern, let spacing, let strokeWidth, let dotRadius, let color, let opacity):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(color, fallback: \.border, opacity: min(max(opacity, 0), 1)),
                params0: SIMD4(Float(max(4, spacing)), Float(max(0.5, strokeWidth)), Float(max(0.5, dotRadius)), 0), mode: pattern.rawValue)
            return .color(EffectShaderID.aaPatternGrid.shader(uniforms))
        case .sdfComposer(let cornerRadius, let morphSmoothness, let rimWidth, let secondaryCenter, let secondaryRadius, let primaryColor, let secondaryColor):
            let sec = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: secondaryCenter.x, y: secondaryCenter.y)
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(primaryColor, fallback: \.accent), secondary: context.resolveColor(secondaryColor, fallback: \.selection),
                params0: SIMD4(Float(max(0, cornerRadius)), Float(max(1, morphSmoothness)), Float(max(0.5, rimWidth)), 0), params1: SIMD4(Float(sec.x), Float(sec.y), Float(max(8, secondaryRadius)), 0)
            )
            return .color(EffectShaderID.sdfShapeComposer.shader(uniforms))
        case .jumpFloodOutline(let maxDistance, let strokeWidth, let color):
            let clampedDistance = min(max(maxDistance, 1), 24)
            let uniforms = EffectUniforms.make(primary: context.resolveColor(color, fallback: \.accent), params0: SIMD4(Float(clampedDistance), Float(min(max(strokeWidth, 0.5), 8)), 0, 0))
            return .layer(EffectShaderID.jumpFloodOutline.shader(uniforms), maxSampleOffset: CGSize(width: clampedDistance, height: clampedDistance))
        case .reactionDiffusion(let scale, let feedRate, let killRate, let diffusionA, let diffusionB, let opacity, let primaryColor, let secondaryColor, let seed):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(primaryColor, fallback: \.accent), secondary: context.resolveColor(secondaryColor, fallback: \.canvas),
                params0: SIMD4(Float(max(2, scale)), Float(min(max(feedRate, 0.01), 0.12)), Float(min(max(opacity, 0), 1)), Float(min(max(killRate, 0.03), 0.08))),
                params1: SIMD4(Float(max(0, diffusionA)), Float(max(0, diffusionB)), 0, 0), seed: seed, time: Float(context.time))
            return .color(EffectShaderID.reactionDiffusionPattern.shader(uniforms))
        }
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        switch self {
        case .plasma(let frequency, let speed, let intensity, _, _):
            let uniforms = PlasmaUniforms(
                bounds: SIMD4(0, 0, Float(destination.width), Float(destination.height)), time: Float(context.time), frequency: Float(max(1, frequency)), speed: Float(speed),
                intensity: Float(min(max(intensity, 0), 1)))
            try EffectLibrary.dispatchCompute(label: "Effects.PlasmaEnergyField", uniforms: uniforms, steps: [("field_procedural_plasma", nil, destination)], into: &graph)
        case .reactionDiffusion:
            let _: Void =
                switch source.width == destination.width && source.height == destination.height && source !== destination && source.device === destination.device {
                case true: ()
                case false: throw .init(subject: "Effects.ReactionDiffusionSim", reason: .invalidPassUsage("Reaction diffusion requires distinct, equal-sized textures on one Metal device"))
                }
            let uniforms = try reactionUniforms(budget: budget)
            try EffectLibrary.dispatchCompute(label: "Effects.ReactionDiffusionSim", uniforms: uniforms, steps: [("field_reaction_diffusion", source, destination)], into: &graph)
        case .themeBackdrop, .starfield, .depthFog, .noiseField, .lightning, .patternGrid, .sdfComposer, .jumpFloodOutline:
            throw .init(subject: "Effects.FieldEffect", reason: .invalidPassUsage("Effect case has no compute path"))
        }
    }

    public func encodeStep(
        session: ComputeEffectSession, width: Int, height: Int, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph, pixelFormat: MTLPixelFormat = .rg32Float
    ) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let label = "Effects.ReactionDiffusionSim"
        switch self {
        case .plasma:
            let output = try session.makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: "Effects.PlasmaEnergyField")
            try encode(source: output, destination: output, context: context, budget: budget, into: &graph)
            return output
        case .reactionDiffusion(let scale, _, _, _, _, _, _, _, let seed) where [.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(pixelFormat):
            let fieldScale = Float(max(1, scale))
            let field = try session.resources(of: Self.self, for: (width, height, pixelFormat, fieldScale, seed), by: ==, on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
                let initialized = try session.makeBuffer(length: MemoryLayout<UInt32>.stride, options: .storageModeShared, label: label)
                unsafe initialized.contents().storeBytes(of: UInt32(0), as: UInt32.self)
                return (
                    current: try session.makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: label),
                    next: try session.makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: label), initialized: initialized
                )
            }
            let seedArguments = try graph.scratch.allocate(seed)
            let scaleArguments = try graph.scratch.allocate(fieldScale)
            let uniforms = try graph.scratch.allocate(reactionUniforms(budget: budget))
            let steps: [(function: String, buffers: [BufferBinding], textures: [any MTLTexture])] = [
                (
                    "field_reaction_diffusion_seed",
                    [.buffer(seedArguments.buffer, offset: seedArguments.offset), .buffer(scaleArguments.buffer, offset: scaleArguments.offset), .buffer(field.initialized)], [field.current]
                ), ("field_reaction_diffusion", [.buffer(uniforms.buffer, offset: uniforms.offset)], [field.next, field.current])
            ]
            let dispatches = try steps.map { dispatch throws(DomainError<MetalPipelineReason>) in
                (pipeline: try EffectLibrary.computePipeline(dispatch.function, device: session.device), table: try graph.argumentTable(buffers: dispatch.buffers, textures: dispatch.textures))
            }
            let usages = [
                PassResourceUsage(resource: field.current, access: .readWrite(stages: [.dispatch, .blit])),
                PassResourceUsage(resource: field.initialized, access: .readWrite(stages: [.dispatch, .blit])), PassResourceUsage(resource: field.next, access: .readWrite(stages: [.dispatch, .blit]))
            ]
            try graph.computePass(label: label, usages: usages) { scope in
                dispatches.forEach { dispatch in
                    scope.setComputePipelineState(dispatch.pipeline)
                    scope.setArgumentTable(dispatch.table)
                    scope.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                    scope.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: [.dispatch, .blit])
                }
                scope.fill(buffer: field.initialized, range: 0..<MemoryLayout<UInt32>.stride, value: 1)
                scope.copy(from: field.next, to: field.current)
            }
            return field.next
        case .reactionDiffusion: throw .init(subject: label, reason: .invalidPassUsage("Reaction diffusion requires two floating-point channels"))
        case .themeBackdrop, .starfield, .depthFog, .noiseField, .lightning, .patternGrid, .sdfComposer, .jumpFloodOutline:
            throw .init(subject: label, reason: .invalidPassUsage("Effect case has no evolving field"))
        }
    }

    private func reactionUniforms(budget: EffectBudget) throws(DomainError<MetalPipelineReason>) -> ReactionDiffusionUniforms {
        switch self {
        case .reactionDiffusion(_, let feedRate, let killRate, let diffusionA, let diffusionB, let opacity, _, _, _):
            ReactionDiffusionUniforms(
                feedRate: Float(min(max(feedRate, 0.01), 0.12)), killRate: Float(min(max(killRate, 0.03), 0.08)), diffusionA: Float(max(0, diffusionA)), diffusionB: Float(max(0, diffusionB)),
                deltaTime: budget.isPaused ? 0 : 0.85, tintShift: Float(min(max(opacity, 0), 1)))
        default: throw .init(subject: "Effects.ReactionDiffusionSim", reason: .invalidPassUsage("Effect case has no reaction state"))
        }
    }
}
