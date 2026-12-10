public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import ShaderABI
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ParticleSimulation: SurfaceEffect, ComputeEffect {
    public enum Preset: String, Hashable, CaseIterable, Sendable {
        case ambient
        case confetti
        case fire
        case fireworks
        case magic
        case rain
        case smoke
        case snow
        case spark
        case vortex

        public var parameters: (gravity: SIMD2<Float>, damping: Float, count: UInt32) {
            switch self {
                case .ambient: (SIMD2(0, 6), 0.3, 256)
                case .confetti: (SIMD2(0, -140), 1.4, 512)
                case .fire: (SIMD2(0, 120), 0.5, 512)
                case .fireworks: (SIMD2(0, -180), 1.8, 768)
                case .magic: (SIMD2(0, 24), 0.6, 384)
                case .rain: (SIMD2(-40, -520), 0.05, 768)
                case .smoke: (SIMD2(12, 48), 0.9, 256)
                case .snow: (SIMD2(8, -55), 0.8, 384)
                case .spark: (SIMD2(0, -240), 1.1, 640)
                case .vortex: (SIMD2(0, 0), 0.25, 640)
            }
        }
    }

    public let preset: Preset
    public let particleCount: UInt32
    public let gravity: SIMD2<Float>
    public let damping: CGFloat
    public let tint: Color
    public let seed: UInt32

    public init(
        preset: Preset = .ambient,
        particleCount: UInt32? = nil,
        gravity: SIMD2<Float>? = nil,
        damping: CGFloat? = nil,
        tint: Color = .white,
        seed: UInt32 = 1,
    ) {
        let base = preset.parameters
        self.preset = preset
        self.particleCount = particleCount ?? base.count
        self.gravity = gravity ?? base.gravity
        self.damping = damping ?? CGFloat(base.damping)
        self.tint = tint
        self.seed = seed
    }

    public var requiresClock: Bool { true }

    public func appendPasses(in _: CGSize, context: EffectContext, budget: EffectBudget, into passes: inout [EffectPass]) {
        guard budget.permitsShaders else { return }
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tint),
            params0: SIMD4(Float(min(max(particleCount / 32, 3), 18)), 0.16, 0.3, 0),
            seed: seed,
            time: Float(context.time),
        )
        passes.append(.inline(.color(ShaderCatalog.bokehParticleField.shader(uniforms))))
    }

    public func encode(
        source _: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let device = destination.device
        let stepPipeline = try EffectLibrary.cachedMetal4ComputePipeline(
            functionName: "particle_step",
            subject: "Effects.ParticleSimulation",
            device: device,
        )
        let renderPipeline = try EffectLibrary.cachedMetal4ComputePipeline(
            functionName: "particle_render",
            subject: "Effects.ParticleSimulation",
            device: device,
        )
        let colorRGBA = context.resolveRGBA(tint)
        let width = Float(destination.width)
        let height = Float(destination.height)
        let count = Int(max(1, particleCount))
        let initialStates = (0..<count).map { index in
            let frac = Float(index) / Float(count)
            return rasm_particle_state(
                position_velocity: SIMD4(width * frac, height * (0.2 + 0.6 * frac), Float(index % 7) - 3.0, Float((index * 3) % 9) - 4.0),
                color: colorRGBA,
                life: 0.25 + 0.75 * frac,
                size: 4.0,
                active: 1,
                seed: seed &+ UInt32(index),
            )
        }
        let particlesSlice = try graph.scratch.allocate(initialStates.span)
        let uniforms = rasm_particle_uniforms(
            bounds: SIMD4(width * 0.5, height * 0.5, width, height),
            gravity: SIMD4(gravity.x, gravity.y, 0, 0),
            delta_time: budget.isPaused ? 0 : Float(budget.frameInterval ?? (1.0 / 120.0)),
            damping: Float(damping),
            particle_count: particleCount,
            seed: seed,
        )
        let uniformsSlice = try graph.scratch.allocate(uniforms)
        let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 2, textures: 1))
        let writer = ArgumentTableWriter(table: table)
        writer.setTexture(destination, at: 0)
        writer.setAddress(particlesSlice.gpuAddress, at: 0)
        writer.setAddress(uniformsSlice.gpuAddress, at: 1)
        graph.residency.retain(destination)
        graph.residency.retain(table: table)
        graph.residency.retain(computePipeline: stepPipeline)
        graph.residency.retain(computePipeline: renderPipeline)
        try graph.computePass(label: "Effects.ParticleSimulation") { scope in
            scope.setArgumentTable(table)
            scope.setComputePipelineState(stepPipeline)
            scope.dispatchThreads(MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            scope.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            scope.setComputePipelineState(renderPipeline)
            scope.dispatchThreads(
                MTLSize(width: destination.width, height: destination.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1),
            )
        }
    }
}

public struct StreamFunctionFluidDust: ColorSurfaceEffect {
    public let scale: CGFloat
    public let speed: CGFloat
    public let intensity: CGFloat
    public let tint: Color
    public let seed: UInt32

    public init(
        scale: CGFloat = 5,
        speed: CGFloat = 0.45,
        intensity: CGFloat = 0.65,
        tint: Color = .white,
        seed: UInt32 = 17,
    ) {
        self.scale = max(2, scale)
        self.speed = speed
        self.intensity = min(max(intensity, 0), 1)
        self.tint = tint
        self.seed = seed
    }

    public var requiresClock: Bool { speed != 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tint),
            params0: SIMD4(Float(scale), Float(speed), Float(intensity), 0),
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.fluidDustVeil.shader(uniforms)
    }
}

public struct OpticalBokehParticles: ColorSurfaceEffect {
    public let densityScale: CGFloat
    public let orbRadius: CGFloat
    public let speed: CGFloat
    public let primaryColor: Color
    public let secondaryColor: Color
    public let seed: UInt32

    public init(
        densityScale: CGFloat = 7,
        orbRadius: CGFloat = 0.24,
        speed: CGFloat = 0.35,
        primaryColor: Color = .cyan,
        secondaryColor: Color = .indigo,
        seed: UInt32 = 23,
    ) {
        self.densityScale = min(max(densityScale, 3), 18)
        self.orbRadius = min(max(orbRadius, 0.08), 0.45)
        self.speed = speed
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.seed = seed
    }

    public var requiresClock: Bool { speed != 0 }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(primaryColor),
            secondary: context.resolveRGBA(secondaryColor),
            params0: SIMD4(Float(densityScale), Float(orbRadius), Float(speed), 0),
            seed: seed,
            time: Float(context.time),
        )
        return ShaderCatalog.bokehParticleField.shader(uniforms)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ParticleSimulation {
    public static func particles(_ preset: ParticleSimulation.Preset = .ambient, tint: Color = .white) -> ParticleSimulation {
        ParticleSimulation(preset: preset, tint: tint)
    }
}

extension SurfaceEffect where Self == StreamFunctionFluidDust {
    public static func fluidDust(scale: CGFloat = 5, speed: CGFloat = 0.45, intensity: CGFloat = 0.65, tint: Color = .white) -> StreamFunctionFluidDust {
        StreamFunctionFluidDust(scale: scale, speed: speed, intensity: intensity, tint: tint)
    }
}

extension SurfaceEffect where Self == OpticalBokehParticles {
    public static func bokehParticles(densityScale: CGFloat = 7, orbRadius: CGFloat = 0.24, speed: CGFloat = 0.35) -> OpticalBokehParticles {
        OpticalBokehParticles(densityScale: densityScale, orbRadius: orbRadius, speed: speed)
    }
}
