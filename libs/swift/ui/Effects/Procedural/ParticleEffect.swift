internal import simd
internal import Algorithms
internal import Interface
public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum ParticleEffect: InlineSurfaceEffect, ComputeEffect {
    public struct Dynamics: Equatable, Sendable {
        public enum Emitter: UInt32, CaseIterable, Sendable { case box, ellipse, ring, point }

        public struct Flocking: Equatable, Sendable {
            public var radius: Float
            public var separation: Float
            public var alignment: Float
            public var cohesion: Float

            public init(radius: Float, separation: Float, alignment: Float, cohesion: Float) {
                self.radius = radius
                self.separation = separation
                self.alignment = alignment
                self.cohesion = cohesion
            }
        }

        public var emitter: Emitter
        public var children: UInt32
        public var curlStrength: Float
        public var curlScale: Float?
        public var vortex: Float
        public var flocking: Flocking?
        public var velocityStretch: Float
        public var tumble: Float

        public init(
            emitter: Emitter = .box, children: UInt32 = 0, curlStrength: Float = 0, curlScale: Float? = nil, vortex: Float = 0, flocking: Flocking? = nil, velocityStretch: Float = 0, tumble: Float = 0
        ) {
            self.emitter = emitter
            self.children = children
            self.curlStrength = curlStrength
            self.curlScale = curlScale
            self.vortex = vortex
            self.flocking = flocking
            self.velocityStretch = velocityStretch
            self.tumble = tumble
        }

        fileprivate var simulationConstants: FunctionConstants {
            var constants: FunctionConstants = [0: .uint32(emitter.rawValue), 1: .uint32(children), 2: .float(curlStrength), 4: .float(vortex)]
            constants[3] = curlScale.map(FunctionConstantValue.float)
            constants[5] = flocking.map { flock in .float(flock.radius) }
            constants[6] = flocking.map { flock in .float(flock.separation) }
            constants[7] = flocking.map { flock in .float(flock.alignment) }
            constants[8] = flocking.map { flock in .float(flock.cohesion) }
            return constants
        }

        fileprivate var renderingConstants: FunctionConstants { [9: .float(velocityStretch), 10: .float(tumble)] }
    }

    public enum Preset: String, Hashable, CaseIterable, Sendable {
        case ambient, confetti, fire, fireworks, magic, rain, smoke, snow, spark, vortex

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

        public var dynamics: Dynamics {
            switch self {
            case .ambient: Dynamics(emitter: .ellipse, curlStrength: 2)
            case .confetti: Dynamics(emitter: .ellipse, curlStrength: 18, tumble: 9)
            case .fire: Dynamics(emitter: .point, curlStrength: 28, velocityStretch: 0.003)
            case .fireworks: Dynamics(emitter: .ring, children: 3, velocityStretch: 0.008)
            case .magic: Dynamics(emitter: .ring, children: 1, curlStrength: 30, vortex: 0.9)
            case .rain: Dynamics(velocityStretch: 0.013)
            case .smoke: Dynamics(emitter: .ellipse, curlStrength: 14, curlScale: 48, tumble: 0.6)
            case .snow: Dynamics(curlStrength: 4, curlScale: 72, tumble: 1.5)
            case .spark: Dynamics(emitter: .point, children: 1, velocityStretch: 0.016)
            case .vortex: Dynamics(emitter: .ring, curlStrength: 12, vortex: 3.2, velocityStretch: 0.002)
            }
        }

        fileprivate var size: Float {
            switch self {
            case .ambient: 2
            case .confetti: 3.5
            case .fire: 2.75
            case .fireworks: 2
            case .magic: 2.4
            case .rain: 1.5
            case .smoke: 7
            case .snow: 3
            case .spark: 1.75
            case .vortex: 2.5
            }
        }
    }

    public enum ColorMode: Equatable, Hashable, Sendable {
        case single(Color? = nil)
        case random([Color])
        case ramp([Color])
        case rampRandom([[Color]])

        fileprivate var ramps: [[Color]] {
            switch self {
            case .single(let color): [color.map { [$0] } ?? []]
            case .random(let colors): colors.map { [$0] }
            case .ramp(let colors): [colors]
            case .rampRandom(let palettes): palettes
            }
        }

        fileprivate func colors(in context: EffectContext) -> [[SIMD4<Float>]] {
            let ramps = self.ramps
            return (ramps.isEmpty ? [[]] : ramps).map { colors in colors.isEmpty ? [context.theme.primaryInk] : colors.map(context.resolveRGBA) }
        }
    }

    case simulation(
        preset: Preset = .ambient, particleCount: UInt32? = nil, gravity: SIMD2<Float>? = nil, damping: CGFloat? = nil, colorMode: ColorMode = .single(nil), seed: UInt32 = 1, dynamics: Dynamics? = nil
    )
    case fluidDust(scale: CGFloat = 5, speed: CGFloat = 0.45, intensity: CGFloat = 0.65, tint: Color? = nil, seed: UInt32 = 17)
    case bokehParticles(densityScale: CGFloat = 7, orbRadius: CGFloat = 0.24, speed: CGFloat = 0.35, primaryColor: Color? = nil, secondaryColor: Color? = nil, seed: UInt32 = 23)

    // --- [SURFACE]

    private static let stepFunction = "particle_step"
    private static let renderFunctions = (vertex: "particle_palette_vertex", fragment: "particle_fragment")

    public var drivers: EffectDriver {
        switch self {
        case .simulation: []
        case .fluidDust(_, let speed, _, _, _), .bokehParticles(_, _, let speed, _, _, _): speed != 0 ? .clock : []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .simulation(_, _, _, _, let mode, _, _): Set(mode.ramps.joined())
        case .fluidDust(_, _, _, let tint, _): Set([tint].compactMap(\.self))
        case .bokehParticles(_, _, _, let primary, let secondary, _): Set([primary, secondary].compactMap(\.self))
        }
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        switch self {
        case .simulation(let preset, _, _, _, _, _, let dynamics):
            let behavior = dynamics ?? preset.dynamics
            return [
                .surface(
                    .overlay, configuration: .init(drawableAccess: .renderAttachment),
                    pipelines: [
                        .compute(Self.stepFunction, constants: behavior.simulationConstants),
                        .render(vertex: Self.renderFunctions.vertex, fragment: Self.renderFunctions.fragment, blend: .additive, vertexConstants: behavior.renderingConstants)
                    ]
                ) { graph, drawable, _, _, liveContext, budget, session throws(MetalPipelineError) in
                    try encode(session: session, destination: drawable.texture, context: liveContext, budget: budget, into: &graph)
                }
            ]
        case .fluidDust, .bokehParticles: return [.inline { size in inlinePass(in: size, context: context, budget: budget) }]
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        switch self {
        case .simulation(let preset, let particleCount, let gravity, _, let colorMode, let seed, let dynamics):
            let variant = dynamics ?? preset.dynamics
            let palette = colorMode.colors(in: context).flatMap(\.self)
            let selectedGravity = gravity ?? preset.parameters.gravity
            let count = Double(particleCount ?? preset.parameters.count)
            let speed = Double(hypot(selectedGravity.x, selectedGravity.y)) / 250 + Double(variant.vortex) / 4
            return EffectShaderID.bokehParticleField.pass(
                SIMD4(simd_clamp(count / 32, 3, 18), Double(preset.size / 18), speed, 0), primary: palette.first ?? .zero, secondary: palette.last ?? .zero, seed: seed, time: context.time)
        case .fluidDust(let scale, let speed, let intensity, let tint, let seed):
            return EffectShaderID.fluidDustVeil.pass(
                SIMD4(max(2, scale), speed, simd_clamp(intensity, 0, 1), 0), primary: context.resolveColor(tint, fallback: \.primaryInk), seed: seed, time: context.time)
        case .bokehParticles(let densityScale, let orbRadius, let speed, let primaryColor, let secondaryColor, let seed):
            return EffectShaderID.bokehParticleField.pass(
                SIMD4(simd_clamp(densityScale, 3, 18), simd_clamp(orbRadius, 0.08, 0.45), speed, 0), primary: context.resolveColor(primaryColor, fallback: \.accent),
                secondary: context.resolveColor(secondaryColor, fallback: \.selection), seed: seed, time: context.time)
        }
    }

    // --- [SIMULATION]

    public func encode(source _: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(MetalPipelineError) {
        try encode(session: nil, destination: destination, context: context, budget: budget, into: &graph)
    }

    public func encode(session: ComputeEffectSession?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(MetalPipelineError) {
        let label = "Effects.ParticleSimulation"
        let (preset, count, gravity, damping, colorMode, seed, dynamics) =
            switch self {
            case .simulation(let preset, let count, let gravity, let damping, let colorMode, let seed, let dynamics): (preset, count, gravity, damping, colorMode, seed, dynamics)
            case .fluidDust, .bokehParticles: throw MetalPipelineError(subject: label, reason: .invalidPassUsage("This effect has no particle simulation"))
            }
        let device = destination.device
        let pool = session ?? ComputeEffectSession(device: device)
        let presetParameters = preset.parameters
        let countValue = max(1, Int(count ?? presetParameters.count))
        let byteLength = countValue * MemoryLayout<ParticleState>.stride
        switch (byteLength <= device.maxBufferLength, destination.device === graph.commandQueue.device && destination.textureType == .type2D, pool.device === device) {
        case (true, true, true): ()
        case (false, _, _): throw .init(subject: label, reason: .resourceCreationFailed("Particle count exceeds device buffer capacity"))
        default: throw .init(subject: label, reason: .invalidPassUsage("Particles require resources on one Metal device"))
        }
        let behavior = dynamics ?? preset.dynamics
        let stepPipeline = try EffectLibrary.computePipeline(Self.stepFunction, device: device, constants: behavior.simulationConstants)
        let renderPipeline = try EffectLibrary.additivePipeline(
            vertex: Self.renderFunctions.vertex, fragment: Self.renderFunctions.fragment, pixelFormat: destination.pixelFormat, device: device, constants: behavior.renderingConstants)
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let palette = colorMode.colors(in: context)
        let stops = palette.flatMap(\.self).map { EffectContext.convertLinearDisplayP3($0, to: context.destination) }
        try PassGraph.require(UInt32(exactly: stops.count) != nil, subject: label, message: "Particle palette exceeds addressable stops")
        let offsets = palette.map(\.count).reductions(0, +)
        let ranges = zip(offsets, palette).map { offset, values in SIMD2(UInt32(offset), UInt32(values.count)) }
        let state = try pool.resources(of: Self.self, for: (countValue, destination.width, destination.height, preset.size, seed), in: graph) { () throws(MetalPipelineError) in
            let current = try pool.makeBuffer(length: byteLength, options: .storageModeShared, label: "Effects.ParticleState")
            let initial = (0..<countValue).lazy.map { index in ParticleState(positionVelocity: .zero, color: .zero, life: 0, size: preset.size, active: 0, seed: seed &+ UInt32(index)) }
            let particles = unsafe current.contents().bindMemory(to: ParticleState.self, capacity: countValue)
            _ = unsafe UnsafeMutableBufferPointer(start: particles, count: countValue).initialize(from: initial)
            let previous = try pool.makeBuffer(length: byteLength, options: .storageModePrivate, label: "Effects.ParticlePrevious")
            let liveIndices = try pool.makeBuffer(length: countValue * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Effects.ParticleLiveIndices")
            return (current: current, previous: previous, liveIndices: liveIndices)
        }
        let selected = gravity ?? presetParameters.gravity
        let uniforms = ParticleUniforms(
            bounds: SIMD4(lowHalf: extent * 0.5, highHalf: extent), gravity: SIMD4(lowHalf: SIMD2(selected.x, -selected.y), highHalf: .zero),
            deltaTime: budget.isPaused ? 0 : Float(context.frameTiming?.elapsed ?? 1.0 / 60.0), damping: Float(damping ?? CGFloat(presetParameters.damping)), particleCount: UInt32(countValue),
            seed: seed)
        let parameters = try graph.scratch.allocate(uniforms)
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let targetExtent = try graph.scratch.allocate(extent)
        let paletteColors = try graph.scratch.allocate(stops.span)
        let paletteRanges = try graph.scratch.allocate(ranges.span)
        let paletteCount = try graph.scratch.allocate(UInt32(ranges.count))
        let grid = MTLSize(width: countValue, height: 1, depth: 1)
        let group = try Renderer.threadgroupSize(for: .threads(grid), pipeline: stepPipeline, label: Self.stepFunction)
        let step = ProceduralDispatch(
            Self.stepFunction, textures: [], buffers: [.buffer(state.previous), parameters.binding, .buffer(state.liveIndices), indirect.binding, .buffer(state.current)],
            reads: [state.previous, indirect.buffer], writes: [state.liveIndices, indirect.buffer, state.current], grid: grid)
        let stepTable = try graph.argumentTable(buffers: step.buffers)
        let renderTable = try graph.argumentTable(buffers: [
            .buffer(state.current), targetExtent.binding, .buffer(state.liveIndices), paletteColors.binding, paletteRanges.binding, paletteCount.binding
        ])
        try graph.computePass(label: "Effects.ParticleStep") { scope in
            scope.copy(from: state.current, sourceOffset: 0, to: state.previous, destinationOffset: 0, size: byteLength)
            scope.encode(accessing: step.usages) { command in
                command.setArgumentTable(stepTable)
                command.setComputePipelineState(stepPipeline)
                command.dispatchThreads(grid, threadsPerThreadgroup: group)
            }
        }
        let intermediate =
            try destination.usage.contains(.renderTarget)
            ? nil : pool.makeTexture(width: destination.width, height: destination.height, pixelFormat: destination.pixelFormat, label: "Effects.ParticleRender", usage: .renderTarget)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = intermediate ?? destination
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        descriptor.colorAttachments[0].storeAction = .store
        let readers = [state.liveIndices, state.current].map { PassResourceUsage(resource: $0, access: .read(stages: .vertex)) }
        try graph.renderPass(descriptor: descriptor, label: "Effects.ParticleRender", usages: readers) { scope throws(MetalPipelineError) in
            scope.setRenderPipelineState(renderPipeline)
            scope.setArgumentTable(renderTable, atStages: .vertex)
            try scope.drawPrimitives(primitiveType: .triangleStrip, indirectBuffer: indirect.buffer, indirectOffset: indirect.offset)
        }
        switch intermediate {
        case nil: break
        case let renderTarget?: try graph.computePass(label: "Effects.ParticleResolve") { scope in scope.copy(from: renderTarget, to: destination) }
        }
    }
}
