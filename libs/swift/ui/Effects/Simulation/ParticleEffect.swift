internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public enum ParticleEffect: InlineSurfaceEffect, ComputeEffect {
    public struct Dynamics: Equatable, Sendable {
        public enum Emitter: UInt32, CaseIterable, Sendable {
            case box
            case ellipse
            case ring
            case point
        }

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

        fileprivate var flocks: Flocking? { flocking.flatMap { flock in flock.radius > 0 && (flock.separation != 0 || flock.alignment != 0 || flock.cohesion != 0) ? flock : nil } }

        fileprivate var constants: FunctionConstants { [0: .bool(curlStrength != 0), 1: .bool(flocks != nil)] }
    }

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
    private static let pointsFunction = "particle_points"
    private static let neighborsFunction = "particle_neighbors"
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
                    pipelines: Set(
                        [.compute(Self.stepFunction, constants: behavior.constants), .render(vertex: Self.renderFunctions.vertex, fragment: Self.renderFunctions.fragment, blend: .additive)]
                            + (behavior.flocks == nil ? [] : [.compute(Self.pointsFunction), .compute(Self.neighborsFunction)] + SpatialCellIndex.pipelines))
                ) { graph, drawable, _, _, liveContext, budget, session throws(RenderingError) in
                    try encode(session: session, destination: drawable.texture, context: liveContext, budget: budget, into: &graph)
                }
            ]
        case .fluidDust, .bokehParticles: return [.inline { size in inlinePass(in: size, context: context, budget: budget) }]
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass { draw(context: context).inline }

    private func draw(context: EffectContext) -> EffectDraw {
        switch self {
        case .simulation(let preset, let particleCount, let gravity, _, let colorMode, let seed, let dynamics):
            let variant = dynamics ?? preset.dynamics
            let palette = colorMode.colors(in: context).flatMap(\.self)
            let selectedGravity = gravity ?? preset.parameters.gravity
            let count = Double(particleCount ?? preset.parameters.count)
            let speed = Double(hypot(selectedGravity.x, selectedGravity.y)) / 250 + Double(variant.vortex) / 4
            let record = BokehFieldRecord(density: Float(simd_clamp(count / 32, 3, 18)), radius: Float(preset.size / 18), travel: Float(context.time * speed), seed: seed)
            return EffectDraw(ProceduralFunction.bokehField, record, colors: [palette.first ?? .zero, palette.last ?? .zero])
        case .fluidDust(let scale, let speed, let intensity, let tint, let seed):
            let record = DustVeilRecord(scale: Float(max(2, scale)), drift: Float(context.time * speed), intensity: Float(simd_clamp(intensity, 0, 1)), seed: seed)
            return EffectDraw(ProceduralFunction.dustVeil, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)])
        case .bokehParticles(let densityScale, let orbRadius, let speed, let primaryColor, let secondaryColor, let seed):
            let record = BokehFieldRecord(density: Float(simd_clamp(densityScale, 3, 18)), radius: Float(simd_clamp(orbRadius, 0.08, 0.45)), travel: Float(context.time * speed), seed: seed)
            return EffectDraw(ProceduralFunction.bokehField, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)])
        }
    }

    // --- [SIMULATION]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .simulation: try encode(session: session, destination: destination, context: context, budget: budget, into: &graph)
        case .fluidDust, .bokehParticles: try draw(context: context).encode(source: source, destination: destination, context: context, into: &graph)
        }
    }

    public func encode(session: ComputeEffectSession, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError) {
        let (preset, count, gravity, damping, colorMode, seed, dynamics) =
            switch self {
            case .simulation(let preset, let count, let gravity, let damping, let colorMode, let seed, let dynamics): (preset, count, gravity, damping, colorMode, seed, dynamics)
            case .fluidDust, .bokehParticles: throw RenderingError(.unmet(.effectCase))
            }
        let device = destination.device
        let presetParameters = preset.parameters
        let countValue = max(1, Int(count ?? presetParameters.count))
        let byteLength = countValue * MemoryLayout<ParticleState>.stride
        try RenderingError.require(byteLength <= device.maxBufferLength, .capacity(countValue, limit: device.maxBufferLength / MemoryLayout<ParticleState>.stride))
        try RenderingError.require(destination.device === graph.commandQueue.device && session.device === device, .sameDevice)
        try RenderingError.require(destination.textureType == .type2D, .textureType(destination.textureType))
        let behavior = dynamics ?? preset.dynamics
        let renderPipeline = try EffectLibrary.additivePipeline(vertex: Self.renderFunctions.vertex, fragment: Self.renderFunctions.fragment, pixelFormat: destination.pixelFormat, device: device)
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let palette = colorMode.colors(in: context)
        let stops = palette.flatMap(\.self).map { EffectContext.convertLinearDisplayP3($0, to: context.destination) }
        try RenderingError.require(UInt32(exactly: stops.count) != nil, .capacity(stops.count, limit: Int(UInt32.max)))
        let offsets = palette.map(\.count).reductions(0, +)
        let ranges = zip(offsets, palette).map { offset, values in SIMD2(UInt32(offset), UInt32(values.count)) }
        let state = try session.resources(of: Self.self, for: (countValue, destination.width, destination.height, preset.size, seed), in: graph) { () throws(RenderingError) in
            let current = try session.makeBuffer(length: byteLength, options: .storageModeShared, label: "Effects.ParticleState")
            let initial = (0..<countValue).lazy.map { index in ParticleState(positionVelocity: .zero, color: .zero, life: 0, size: preset.size, active: 0, seed: seed &+ UInt32(index)) }
            let particles = unsafe current.contents().bindMemory(to: ParticleState.self, capacity: countValue)
            _ = unsafe UnsafeMutableBufferPointer(start: particles, count: countValue).initialize(from: initial)
            let previous = try session.makeBuffer(length: byteLength, options: .storageModePrivate, label: "Effects.ParticlePrevious")
            let liveIndices = try session.makeBuffer(length: countValue * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Effects.ParticleLiveIndices")
            return (current: current, previous: previous, liveIndices: liveIndices)
        }
        let selected = gravity ?? presetParameters.gravity
        let uniforms = ParticleUniforms(
            bounds: SIMD4(lowHalf: extent * 0.5, highHalf: extent), gravity: SIMD4(lowHalf: SIMD2(selected.x, -selected.y), highHalf: .zero),
            deltaTime: budget.isPaused ? 0 : Float(context.frameTiming?.elapsed ?? 1.0 / 60.0), damping: Float(damping ?? CGFloat(presetParameters.damping)), particleCount: UInt32(countValue),
            seed: seed)
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let targetExtent = try graph.scratch.allocate(extent)
        let paletteColors = try graph.scratch.allocate(stops.span)
        let paletteRanges = try graph.scratch.allocate(ranges.span)
        let paletteCount = try graph.scratch.allocate(UInt32(ranges.count))
        let particles = Pass.Grid.threads(MTLSize(width: countValue, height: 1, depth: 1))
        try graph.encode(Pass.copy(from: state.current, to: state.previous, size: byteLength), label: "Effects.ParticlePrevious")
        let company =
            try behavior.flocks.map { flock throws(RenderingError) in try Self.neighbors(of: state.previous, count: countValue, extent: extent, flock: flock, session: session, into: &graph) } ?? []
        let curlScale = max(behavior.curlScale ?? extent.min() / 2, 1)
        let step = EffectLibrary.pass(
            Self.stepFunction,
            buffers: [
                .buffer(state.previous), .value(uniforms), .buffer(state.liveIndices), .buffer(indirect.buffer, offset: indirect.offset), .buffer(state.current),
                .value(SIMD2(behavior.emitter.rawValue, behavior.children)), .value(SIMD4(behavior.curlStrength, curlScale, behavior.vortex, 0))
            ] + company, constants: behavior.constants, grid: particles)
        try EffectLibrary.encode([step], into: &graph, label: "Effects.ParticleStep")
        let renderTable = try graph.argumentTable(buffers: [
            .buffer(state.current), targetExtent.binding, .buffer(state.liveIndices), paletteColors.binding, paletteRanges.binding, paletteCount.binding,
            try graph.scratch.allocate(SIMD2(max(behavior.velocityStretch, 0), behavior.tumble)).binding
        ])
        let intermediate =
            try destination.usage.contains(.renderTarget)
            ? nil : session.makeTexture(width: destination.width, height: destination.height, pixelFormat: destination.pixelFormat, label: "Effects.ParticleRender", usage: .renderTarget)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = intermediate ?? destination
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        descriptor.colorAttachments[0].storeAction = .store
        let readers = [state.liveIndices, state.current, indirect.buffer].map { PassResourceUsage(resource: $0, access: .read(stages: .vertex)) }
        try graph.renderPass(descriptor: descriptor, label: "Effects.ParticleRender", usages: readers) { scope throws(RenderingError) in
            scope.setRenderPipelineState(renderPipeline)
            scope.setArgumentTable(renderTable, atStages: .vertex)
            try scope.drawPrimitives(primitiveType: .triangleStrip, indirectBuffer: indirect.buffer, indirectOffset: indirect.offset)
        }
        switch intermediate {
        case nil: ()
        case let renderTarget?: try graph.encode(Pass.copy(from: renderTarget, to: destination), label: "Effects.ParticleResolve")
        }
    }

    private struct Flock {
        let radius: Float
        let separation: Float
        let alignment: Float
        let cohesion: Float
        let grid: SIMD2<UInt32>
        let cellSize: Float
        let reserved: Float = 0
    }

    private static func neighbors(
        of particles: any MTLBuffer, count: Int, extent: SIMD2<Float>, flock: Dynamics.Flocking, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> [Pass.Argument] {
        let cellSize = max(flock.radius, (extent.x * extent.y / Float(4 * count)).squareRoot(), 1)
        let size = SIMD2<UInt32>((extent / cellSize).rounded(.up))
        let (points, neighbors) = try session.resources(of: Dynamics.Flocking.self, for: count, in: graph) { () throws(RenderingError) in
            (
                try session.makeBuffer(length: count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate, label: "Effects.ParticlePoints"),
                try session.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate, label: "Effects.ParticleNeighbors")
            )
        }
        let grid = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        try EffectLibrary.encode([EffectLibrary.pass(pointsFunction, buffers: [.buffer(particles), .buffer(points)], grid: grid)], into: &graph)
        let cells = try SpatialCellIndex.encode(points: points, count: count, cellSize: cellSize, size: size, into: &graph, session: session)
        try EffectLibrary.encode([EffectLibrary.pass(neighborsFunction, buffers: [.buffer(particles), .buffer(cells.indices), .buffer(neighbors)], grid: grid)], into: &graph)
        return [
            .value(Flock(radius: flock.radius, separation: flock.separation, alignment: flock.alignment, cohesion: flock.cohesion, grid: size, cellSize: cellSize)), .buffer(neighbors),
            .buffer(cells.offsets)
        ]
    }
}
