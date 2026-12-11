internal import Appearance
public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum ParticleEffect: InlineSurfaceEffect, ComputeEffect {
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

    public enum ColorMode: Equatable, Hashable, Sendable {
        case single(Color? = nil)
        case random([Color])
        case ramp([Color])
        case rampRandom([[Color]])

        internal func resolveRGBA(index: Int, life: Float, context: EffectContext) -> SIMD4<Float> {
            switch self {
                case .single(let color):
                    return context.resolveColor(color, fallback: \.primaryInk)
                case .random(let palette):
                    guard !palette.isEmpty else { return context.theme.primaryInk }
                    return context.resolveRGBA(palette[index % palette.count])
                case .ramp(let stops):
                    return Self.sampleRamp(stops, at: life, context: context)
                case .rampRandom(let ramps):
                    guard !ramps.isEmpty else { return context.theme.primaryInk }
                    return Self.sampleRamp(ramps[index % ramps.count], at: life, context: context)
            }
        }

        private static func sampleRamp(_ stops: [Color], at life: Float, context: EffectContext) -> SIMD4<Float> {
            guard !stops.isEmpty else { return context.theme.primaryInk }
            guard stops.count > 1 else { return context.resolveRGBA(stops[0]) }
            let clamped = min(max(1.0 - life, 0), 1)
            let scaled = clamped * Float(stops.count - 1)
            let low = min(Int(scaled), stops.count - 2)
            let fraction = scaled - Float(low)
            let start = context.resolveRGBA(stops[low])
            let end = context.resolveRGBA(stops[low + 1])
            return start + (end - start) * fraction
        }
    }

    case simulation(
        preset: Preset = .ambient,
        particleCount: UInt32? = nil,
        gravity: SIMD2<Float>? = nil,
        damping: CGFloat? = nil,
        colorMode: ColorMode = .single(nil),
        seed: UInt32 = 1,
    )
    case fluidDust(scale: CGFloat = 5, speed: CGFloat = 0.45, intensity: CGFloat = 0.65, tint: Color? = nil, seed: UInt32 = 17)
    case bokehParticles(densityScale: CGFloat = 7, orbRadius: CGFloat = 0.24, speed: CGFloat = 0.35, primaryColor: Color? = nil, secondaryColor: Color? = nil, seed: UInt32 = 23)

    public var requiresClock: Bool {
        switch self {
            case .simulation: true
            case .fluidDust(_, let speed, _, _, _): speed != 0
            case .bokehParticles(_, _, let speed, _, _, _): speed != 0
        }
    }

    internal func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        switch self {
            case .simulation(let preset, let particleCount, _, _, let colorMode, let seed):
                let count = particleCount ?? preset.parameters.count
                let uniforms = rasm_effect_uniforms.make(
                    primary: colorMode.resolveRGBA(index: 0, life: 1, context: context),
                    params0: SIMD4(Float(min(max(count / 32, 3), 18)), 0.16, 0.3, 0),
                    seed: seed,
                    time: Float(context.time),
                )
                return .color(EffectShaderID.bokehParticleField.shader(uniforms))
            case .fluidDust(let scale, let speed, let intensity, let tint, let seed):
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(tint, fallback: \.primaryInk),
                    params0: SIMD4(Float(max(2, scale)), Float(speed), Float(min(max(intensity, 0), 1)), 0),
                    seed: seed,
                    time: Float(context.time),
                )
                return .color(EffectShaderID.fluidDustVeil.shader(uniforms))
            case .bokehParticles(let densityScale, let orbRadius, let speed, let primaryColor, let secondaryColor, let seed):
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(primaryColor, fallback: \.accent),
                    secondary: context.resolveColor(secondaryColor, fallback: \.selection),
                    params0: SIMD4(Float(min(max(densityScale, 3), 18)), Float(min(max(orbRadius, 0.08), 0.45)), Float(speed), 0),
                    seed: seed,
                    time: Float(context.time),
                )
                return .color(EffectShaderID.bokehParticleField.shader(uniforms))
        }
    }

    public func encode(
        source _: any MTLTexture,
        destination: any MTLTexture,
        context: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        try encode(session: nil, destination: destination, context: context, budget: budget, into: &graph)
    }

    public func encode(
        session: ComputeEffectSession?,
        destination: any MTLTexture,
        context: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        guard case .simulation(let preset, let particleCount, let gravity, let damping, let colorMode, let seed) = self else {
            throw MetalPipelineError(subject: "Effects.ParticleEffect", reason: .invalidPassUsage("Effect case has no compute path"))
        }
        let base = preset.parameters
        let resolvedCount = max(1, Int(particleCount ?? base.count))
        let resolvedGravity = gravity ?? base.gravity
        let resolvedDamping = Float(damping ?? CGFloat(base.damping))
        let device = destination.device
        let stepPipeline = try EffectLibrary.cachedComputePipeline(functionName: "particle_step", subject: "Effects.ParticleSimulation", device: device)
        let renderPipeline = try EffectLibrary.cachedAdditiveRenderPipeline(
            vertexFunction: "particle_vertex",
            fragmentFunction: "particle_fragment",
            pixelFormat: destination.pixelFormat,
            subject: "Effects.ParticleSimulation",
            device: device,
        )
        let width = Float(destination.width)
        let height = Float(destination.height)
        let makeInitialStates: () -> [rasm_particle_state] = {
            (0..<resolvedCount).map { index in
                let frac = Float(index) / Float(resolvedCount)
                let life = 0.25 + 0.75 * frac
                return rasm_particle_state(
                    position_velocity: SIMD4(width * frac, height * (0.2 + 0.6 * frac), Float(index % 7) - 3.0, Float((index * 3) % 9) - 4.0),
                    color: colorMode.resolveRGBA(index: index, life: life, context: context),
                    life: life,
                    size: 4.0,
                    active: 1,
                    seed: seed &+ UInt32(index),
                )
            }
        }
        let byteLength = resolvedCount * MemoryLayout<rasm_particle_state>.stride
        guard byteLength <= device.maxBufferLength else {
            throw MetalPipelineError(subject: "Effects.ParticleSimulation", reason: .resourceCreationFailed("Particle count exceeds device buffer capacity"))
        }
        let persistent = try session.map { activeSession throws(MetalPipelineError) in
            try activeSession.bind(to: graph.commandQueue)
            return try activeSession.particleBuffers(
                count: resolvedCount,
                effect: self,
                extent: SIMD2(destination.width, destination.height),
                context: context,
                initialize: makeInitialStates,
            )
        }
        let scratchPair: (previous: MTLGPUAddress, next: MTLGPUAddress)? =
            try persistent == nil
            ? { () throws(MetalPipelineError) in
                let initial = makeInitialStates()
                let previous = try graph.scratch.allocate(initial.span)
                let next = try graph.scratch.allocate(initial.span)
                return (previous.gpuAddress, next.gpuAddress)
            }() : nil
        let uniforms = rasm_particle_uniforms(
            bounds: SIMD4(width * 0.5, height * 0.5, width, height),
            gravity: SIMD4(resolvedGravity.x, resolvedGravity.y, 0, 0),
            delta_time: budget.isPaused ? 0 : Float(budget.frameInterval ?? (1.0 / 120.0)),
            damping: resolvedDamping,
            particle_count: UInt32(resolvedCount),
            seed: seed,
        )
        let uniformsSlice = try graph.scratch.allocate(uniforms)
        let aliveSlice = try graph.scratch.allocate([UInt32](repeating: 0, count: resolvedCount).span)
        let indirectArgs = MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0)
        let indirectSlice = try graph.scratch.allocate(indirectArgs)
        let targetExtentSlice = try graph.scratch.allocate(SIMD2<Float>(width, height))

        let stepTable = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 5))
        let stepWriter = ArgumentTableWriter(table: stepTable)
        if let persistent {
            stepWriter.setBuffer(persistent.previous, at: 0, residency: &graph.residency)
            stepWriter.setBuffer(persistent.current, at: 4, residency: &graph.residency)
        } else if let scratchPair {
            stepWriter.setAddress(scratchPair.previous, at: 0)
            stepWriter.setAddress(scratchPair.next, at: 4)
        }
        stepWriter.setAddress(uniformsSlice.gpuAddress, at: 1)
        stepWriter.setAddress(aliveSlice.gpuAddress, at: 2)
        stepWriter.setAddress(indirectSlice.gpuAddress, at: 3)

        let renderTable = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 3))
        let renderWriter = ArgumentTableWriter(table: renderTable)
        if let persistent {
            renderWriter.setBuffer(persistent.current, at: 0, residency: &graph.residency)
        } else if let scratchPair {
            renderWriter.setAddress(scratchPair.next, at: 0)
        }
        renderWriter.setAddress(targetExtentSlice.gpuAddress, at: 1)
        renderWriter.setAddress(aliveSlice.gpuAddress, at: 2)

        let particleResource = ResourceID(UInt32(truncatingIfNeeded: indirectSlice.gpuAddress))
        let computeUsages: [PassResourceUsage] =
            [PassResourceUsage(resource: particleResource, access: .write(stages: .dispatch))]
            + (persistent.map { buffers in [PassResourceUsage(resource: ResourceID(buffers.current), access: .readWrite(stages: [.blit, .dispatch]))] } ?? [])
        try graph.computePass(label: "Effects.ParticleStep", usages: computeUsages) { scope in
            if let persistent {
                scope.barrier(afterQueueStages: [.vertex, .dispatch, .blit], beforeStages: [.blit, .dispatch])
                scope.copy(from: persistent.current, sourceOffset: 0, to: persistent.previous, destinationOffset: 0, size: byteLength)
                scope.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch)
            }
            scope.setArgumentTable(stepTable)
            scope.setComputePipelineState(stepPipeline)
            scope.dispatchThreads(MTLSize(width: resolvedCount, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }

        let renderTarget: any MTLTexture = try { () throws(MetalPipelineError) in
            guard !destination.usage.contains(.renderTarget) else { return destination }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: destination.pixelFormat, width: destination.width, height: destination.height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw MetalPipelineError(subject: "Effects.ParticleRender", reason: .resourceCreationFailed("Particle render target"))
            }
            return texture
        }()
        graph.residency.retain(renderTarget)
        let renderDescriptor = MTL4RenderPassDescriptor()
        renderDescriptor.colorAttachments[0].texture = renderTarget
        renderDescriptor.colorAttachments[0].loadAction = .clear
        renderDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        renderDescriptor.colorAttachments[0].storeAction = .store
        let renderUsages: [PassResourceUsage] =
            [
                PassResourceUsage(resource: particleResource, access: .read(stages: .vertex)),
                PassResourceUsage(resource: ResourceID(renderTarget), access: .write(stages: .fragment)),
            ] + (persistent.map { state in [PassResourceUsage(resource: ResourceID(state.current), access: .read(stages: .vertex))] } ?? [])
        try graph.renderPass(descriptor: renderDescriptor, label: "Effects.ParticleRender", usages: renderUsages) { scope in
            scope.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(destination.width), height: Double(destination.height), znear: 0, zfar: 1))
            scope.setScissorRect(MTLScissorRect(x: 0, y: 0, width: destination.width, height: destination.height))
            scope.setRenderPipelineState(renderPipeline)
            scope.setArgumentTable(renderTable, atStages: .vertex)
            scope.drawPrimitives(primitiveType: .triangleStrip, indirectBuffer: indirectSlice.gpuAddress)
        }
        if renderTarget !== destination {
            try graph.computePass(
                label: "Effects.ParticleResolve",
                usages: [
                    PassResourceUsage(resource: ResourceID(renderTarget), access: .read(stages: .blit)),
                    PassResourceUsage(resource: ResourceID(destination), access: .write(stages: .blit)),
                ],
            ) { scope in
                scope.copy(from: renderTarget, to: destination)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ParticleEffect {
    public static func particles(_ effect: ParticleEffect) -> ParticleEffect { effect }
}
