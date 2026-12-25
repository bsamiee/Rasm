internal import Algorithms
public import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ParticleEffect: DrawnEffect {
    public struct Dynamics: Equatable, Sendable {
        public enum Emitter: UInt32, CaseIterable, Sendable {
            case box
            case ellipse
            case ring
            case point

            fileprivate var shape: ParticleEmitter {
                switch self {
                case .box: .box
                case .ellipse: .ellipse
                case .ring: .ring
                case .point: .point
                }
            }
        }

        public enum Boundary: Equatable, Sendable {
            case open
            case floor(restitution: Float)
            case box(restitution: Float)

            fileprivate var reflection: SIMD4<Float> {
                switch self {
                case .open: SIMD4(repeating: -1)
                case .floor(let restitution): SIMD4(-1, -1, -1, min(max(restitution, 0), 1))
                case .box(let restitution): SIMD4(repeating: min(max(restitution, 0), 1))
                }
            }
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
        public var region: CGRect
        public var emissionRate: Float?
        public var lifetime: ClosedRange<Float>
        public var launchSpeed: ClosedRange<Float>
        public var launchAngle: Angle
        public var spread: Angle
        public var boundary: Boundary
        public var radius: ClosedRange<Float>?
        public var opacity: Float
        public var softness: Float
        public var children: UInt32
        public var curlStrength: Float
        public var curlScale: Float?
        public var vortex: Float
        public var flocking: Flocking?
        public var velocityStretch: Float
        public var tumble: Float

        public init(
            emitter: Emitter = .box, region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1), emissionRate: Float? = nil, lifetime: ClosedRange<Float> = 1...3,
            launchSpeed: ClosedRange<Float> = 0...0.02, launchAngle: Angle = .degrees(-90), spread: Angle = .degrees(360), boundary: Boundary = .open, radius: ClosedRange<Float>? = nil,
            opacity: Float = 0.75, softness: Float = 0.8, children: UInt32 = 0, curlStrength: Float = 0, curlScale: Float? = nil, vortex: Float = 0, flocking: Flocking? = nil,
            velocityStretch: Float = 0, tumble: Float = 0
        ) {
            self.emitter = emitter
            self.region = region
            self.emissionRate = emissionRate
            self.lifetime = lifetime
            self.launchSpeed = launchSpeed
            self.launchAngle = launchAngle
            self.spread = spread
            self.boundary = boundary
            self.radius = radius
            self.opacity = opacity
            self.softness = softness
            self.children = children
            self.curlStrength = curlStrength
            self.curlScale = curlScale
            self.vortex = vortex
            self.flocking = flocking
            self.velocityStretch = velocityStretch
            self.tumble = tumble
        }

        fileprivate var flocks: Flocking? { flocking.flatMap { flock in flock.radius > 0 && (flock.separation != 0 || flock.alignment != 0 || flock.cohesion != 0) ? flock : nil } }

        fileprivate var constants: FunctionConstants { [0: .bool(curlStrength != 0), 1: .bool(flocks != nil), 2: .bool(children > 0)] }

        fileprivate func uniforms(
            extent: SIMD2<Float>, gravity: SIMD2<Float>, damping: Float, count: UInt32, radius: ClosedRange<Float>, seed: UInt32, context: EffectContext, budget: EffectBudget
        ) throws(RenderingError) -> ParticleUniforms {
            let side = extent.min()
            let source = region.standardized
            let size = self.radius ?? radius
            let coordinates = [source.midX, source.midY, source.width, source.height].map(Float.init)
            let rate = emissionRate ?? .infinity
            let angle = SIMD2(Float(launchAngle.radians), Float(spread.radians))
            let drag = damping
            try RenderingError.require(
                (coordinates + [
                    lifetime.lowerBound, lifetime.upperBound, launchSpeed.lowerBound, launchSpeed.upperBound, size.lowerBound, size.upperBound, angle.x, angle.y, drag, gravity.x, gravity.y,
                    curlStrength, curlScale ?? 0, vortex, opacity, softness, velocityStretch, tumble
                ]).allSatisfy(\.isFinite) && lifetime.lowerBound > 0 && launchSpeed.lowerBound >= 0 && size.lowerBound > 0 && rate >= 0 && angle.y >= 0 && drag >= 0 && (curlScale ?? 1) > 0,
                .parameters)
            let interval = budget.isPaused ? 0 : Float(context.frameTiming?.elapsed ?? 1.0 / 60.0)
            let slots = (count - 1) / (1 + min(children, count - 1)) + 1
            let probability = interval > 0 ? -expm1(-interval * rate / Float(slots)) : 0
            let clock = context.time.bitPattern
            return ParticleUniforms(
                bounds: SIMD4(lowHalf: extent / 2, highHalf: extent), emitter: SIMD4(coordinates[0], coordinates[1], coordinates[2], coordinates[3]) * SIMD4(lowHalf: extent, highHalf: extent / 2),
                launch: SIMD4(lifetime.lowerBound, lifetime.upperBound, launchSpeed.lowerBound * side, launchSpeed.upperBound * side), reflection: boundary.reflection,
                gravity: gravity * SIMD2(side, -side), deltaTime: interval, damping: exp(-drag * interval), radius: side * SIMD2(size.lowerBound, size.upperBound), direction: angle,
                birthProbability: probability, frameSeed: UInt32(truncatingIfNeeded: clock ^ (clock >> 32)), seed: seed)
        }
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
            case .ambient: (SIMD2(0, 0.006), 0.3, 256)
            case .confetti: (SIMD2(0, -0.14), 1.4, 512)
            case .fire: (SIMD2(0, 0.12), 0.5, 512)
            case .fireworks: (SIMD2(0, -0.18), 1.8, 768)
            case .magic: (SIMD2(0, 0.024), 0.6, 384)
            case .rain: (SIMD2(-0.04, -0.08), 0.05, 320)
            case .smoke: (SIMD2(0.012, 0.048), 0.9, 256)
            case .snow: (SIMD2(0.008, -0.018), 0.8, 384)
            case .spark: (SIMD2(0, -0.24), 1.1, 640)
            case .vortex: (SIMD2(0, 0), 0.25, 640)
            }
        }

        public var dynamics: Dynamics {
            let fire = CGRect(x: 0.42, y: 0.74, width: 0.16, height: 0.08)
            let weather = CGRect(x: 0, y: -0.08, width: 1, height: 0.08)
            switch self {
            case .ambient: return Dynamics(emitter: .ellipse, emissionRate: 78, opacity: 0.32, curlStrength: 0.002)
            case .confetti: return Dynamics(emitter: .ellipse, launchSpeed: 0.14...0.62, spread: .degrees(145), softness: 0.25, curlStrength: 0.018, tumble: 9)
            case .fire:
                return Dynamics(emitter: .ellipse, region: fire, emissionRate: 110, lifetime: 0.5...1.4, launchSpeed: 0.08...0.35, spread: .degrees(60), curlStrength: 0.028, velocityStretch: 0.003)
            case .fireworks: return Dynamics(emitter: .ring, region: fire, emissionRate: 24, launchSpeed: 0.24...0.75, spread: .degrees(24), children: 3, velocityStretch: 0.008)
            case .magic: return Dynamics(emitter: .ring, children: 1, curlStrength: 0.030, vortex: 0.9)
            case .rain:
                return Dynamics(
                    region: weather, emissionRate: 100, lifetime: 1.7...3.4, launchSpeed: 0.42...0.92, launchAngle: .degrees(82), spread: .degrees(12), opacity: 0.24, softness: 0.6,
                    curlStrength: 0.026, curlScale: 0.22, velocityStretch: 0.026)
            case .smoke: return Dynamics(emitter: .ellipse, region: fire, emissionRate: 76, opacity: 0.22, curlStrength: 0.014, curlScale: 0.048, tumble: 0.6)
            case .snow:
                return Dynamics(
                    region: weather, emissionRate: 58, lifetime: 5...11, launchSpeed: 0.07...0.22, launchAngle: .degrees(90), spread: .degrees(35), opacity: 0.57, curlStrength: 0.028,
                    curlScale: 0.072, tumble: 1.5)
            case .spark:
                return Dynamics(
                    emitter: .ellipse, region: CGRect(x: 0.47, y: 0.46, width: 0.06, height: 0.08), emissionRate: 120, launchSpeed: 0.12...0.52, spread: .degrees(125), children: 1,
                    velocityStretch: 0.036)
            case .vortex: return Dynamics(emitter: .ring, curlStrength: 0.012, vortex: 3.2, velocityStretch: 0.002)
            }
        }

        fileprivate var radius: ClosedRange<Float> {
            switch self {
            case .ambient: 0.0012...0.0034
            case .confetti: 0.0028...0.007
            case .fire: 0.003...0.009
            case .fireworks: 0.001...0.0035
            case .magic: 0.0016...0.0048
            case .rain: 0.0004...0.00145
            case .smoke: 0.003...0.018
            case .snow: 0.00065...0.0052
            case .spark: 0.0006...0.0036
            case .vortex: 0.0012...0.004
            }
        }

        fileprivate func ramp(_ authored: ColorMode) -> ColorMode {
            switch (self, authored) {
            case (.fire, .single(nil)), (.spark, .single(nil)), (.fireworks, .single(nil)):
                .ramp([Color(red: 1, green: 0.91, blue: 0.67), Color(red: 1, green: 0.43, blue: 0.12), Color(red: 0.85, green: 0.15, blue: 0.04)])
            case (.rain, .single(nil)): .ramp([Color(red: 0.76, green: 0.86, blue: 1), .white])
            case (.snow, .single(nil)): .single(.white)
            default: authored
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
    case fluidDust(
        motes: Scatter = Scatter(spacing: 0.034, size: 0.002, brightness: -2.6, levels: 3, growth: 0.45, rise: 0.8, parallax: 0.4, seed: 17), speed: Double = 0.02, direction: Angle = .degrees(40),
        eddy: Double = 0.2, turbulence: Double = 0.01, tint: Color = Color(red: 1, green: 0.87, blue: 0.7))
    case bokehParticles(
        lights: Scatter = Scatter(spacing: 0.21, size: 0.033, density: 0.32, brightness: -1.05, evenness: 0.4, levels: 3, growth: 1.15, rise: 0.25), speed: Double = 0.007,
        direction: Angle = .degrees(-40), aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 1), rim: Double = 0.55, softness: Double = 0.25, catEye: Double = 0.45,
        primaryColor: Color = Color(.sRGBLinear, red: 1, green: 0.46, blue: 0.09), secondaryColor: Color = Color(.sRGBLinear, red: 0.16, green: 0.52, blue: 1), depth: Double = 2.6,
        variation: Double = 0.85, focus: Double = 1, defocus: Double = 0.018, fringe: Double = 0.05)

    private static let stepFunction = "particle_step"
    private static let pointsFunction = "particle_points"
    private static let neighborsFunction = "particle_neighbors"
    private static let renderFunctions = (vertex: "particle_palette_vertex", fragment: "particle_fragment")

    public var drivers: EffectDriver {
        switch self {
        case .simulation: []
        case .fluidDust(let motes, let speed, _, _, _, _), .bokehParticles(let motes, let speed, _, _, _, _, _, _, _, _, _, _, _, _): motes.drivers.union(speed == 0 ? [] : .clock)
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .simulation(let preset, _, _, _, let mode, _, _): Set(preset.ramp(mode).ramps.joined())
        case .fluidDust(_, _, _, _, _, let tint): [tint]
        case .bokehParticles(_, _, _, _, _, _, _, let primary, let secondary, _, _, _, _, _): [primary, secondary]
        }
    }

    // --- [DRAWING]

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

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        switch self {
        case .simulation: return .unchanged
        case .fluidDust(let motes, let speed, let direction, let eddy, let turbulence, let tint):
            let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(context.time * speed)
            let color = context.resolveRGBA(tint)
            let record = BokehFieldRecord(
                lights: motes.record(at: context.time, travel: travel, stream: BokehFieldRecord.self), iris: Aperture(roundness: 1).record, rim: 0, softness: 1, clipping: 0, eddy: Float(max(0.001, eddy)),
                turbulence: Float(min(max(turbulence, 0), motes.spacing)), evolution: Float(context.time * speed / max(0.001, eddy)), depth: 1, variation: 0, focus: 1, defocus: 0, fringe: 0, strata: 0
            )
            return EffectDraw(ProceduralFunction.bokehField, record, colors: [color, color], images: motes.pictures, reach: motes.needsLight ? size : .zero)
        case .bokehParticles(
            let lights, let speed, let direction, let aperture, let rim, let softness, let catEye, let primary, let secondary, let depth, let variation, let focus, let defocus, let fringe):
            let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(context.time * speed)
            let record = BokehFieldRecord(
                lights: lights.record(at: context.time, travel: travel, stream: BokehFieldRecord.self), iris: aperture.record, rim: Float(max(0, rim)), softness: Float(min(max(0, softness), 1)),
                clipping: Float(min(max(catEye, 0), 1)), eddy: 0, turbulence: 0, evolution: 0, depth: Float(max(1, depth)), variation: Float(max(0, variation)),
                focus: Float(pow(max(1, depth), -focus)), defocus: Float(max(0, defocus)), fringe: Float(fringe), strata: speed == 0 || variation <= 0 || depth <= 1 ? 1 : 4)
            return EffectDraw(
                ProceduralFunction.bokehField, record, colors: [context.resolveRGBA(primary), context.resolveRGBA(secondary)], images: lights.pictures, reach: lights.needsLight ? size : .zero)
        }
    }

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .simulation: try encode(session: session, destination: destination, context: context, budget: budget, into: &graph)
        case .fluidDust, .bokehParticles: try encode(source: source, image: nil, destination: destination, context: context, budget: budget, into: &graph)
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
        try RenderingError.require(destination.device === graph.commandQueue.device && session.device === device, .sameDevice)
        try RenderingError.require(destination.textureType == .type2D, .textureType(destination.textureType))
        let behavior = dynamics ?? preset.dynamics
        let renderPipeline = try EffectLibrary.additivePipeline(vertex: Self.renderFunctions.vertex, fragment: Self.renderFunctions.fragment, pixelFormat: destination.pixelFormat, device: device)
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let uniforms = try behavior.uniforms(
            extent: extent, gravity: gravity ?? presetParameters.gravity, damping: Float(damping ?? CGFloat(presetParameters.damping)), count: UInt32(countValue), radius: preset.radius, seed: seed,
            context: context, budget: budget)
        let palette = preset.ramp(colorMode).colors(in: context)
        let stops = palette.flatMap(\.self).map { EffectContext.convertLinearDisplayP3($0, to: context.destination) }
        try RenderingError.require(UInt32(exactly: stops.count) != nil, .capacity(stops.count, limit: Int(UInt32.max)))
        let offsets = palette.map(\.count).reductions(0, +)
        let ranges = zip(offsets, palette).map { offset, values in SIMD2(UInt32(offset), UInt32(values.count)) }
        let state = try session.resources(of: Self.self, for: (countValue, destination.width, destination.height, preset, seed, behavior.children), in: graph) { allocator throws(RenderingError) in
            let current = try allocator.buffer(of: ParticleState.self, count: countValue, options: .storageModeShared, label: "Effects.ParticleState")
            let initial = (0..<countValue).lazy.map { index in ParticleState(positionVelocity: .zero, life: 0, size: 0, active: 0, seed: seed &+ UInt32(index)) }
            let particles = unsafe current.contents().bindMemory(to: ParticleState.self, capacity: countValue)
            _ = unsafe UnsafeMutableBufferPointer(start: particles, count: countValue).initialize(from: initial)
            let previous = try behavior.children > 0 ? allocator.buffer(of: ParticleState.self, count: countValue, label: "Effects.ParticlePrevious") : nil
            let liveIndices = try allocator.buffer(of: UInt32.self, count: countValue, label: "Effects.ParticleLiveIndices")
            return (current: current, previous: previous, liveIndices: liveIndices)
        }
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let targetExtent = try graph.scratch.allocate(extent)
        let paletteColors = try graph.scratch.allocate(stops.span)
        let paletteRanges = try graph.scratch.allocate(ranges.span)
        let paletteCount = try graph.scratch.allocate(UInt32(ranges.count))
        let particles = Pass.Grid.threads(MTLSize(width: countValue, height: 1, depth: 1))
        switch state.previous {
        case let previous?: try graph.encode(Pass.copy(from: state.current, to: previous, size: state.current.length), label: "Effects.ParticlePrevious")
        case nil: ()
        }
        let company =
            try behavior.flocks.map { flock throws(RenderingError) in try Self.neighbors(of: state.current, count: countValue, extent: extent, flock: flock, session: session, into: &graph) } ?? []
        let side = extent.min()
        let curlScale = max((behavior.curlScale ?? 0.5) * side, Float.leastNormalMagnitude)
        let rendering = SIMD4(max(behavior.velocityStretch, 0), behavior.tumble, min(max(behavior.opacity, 0), 1), min(max(behavior.softness, 0), 1))
        let emission = ParticleEmissionRecord(shape: behavior.emitter.shape, children: behavior.children)
        let forces = ParticleForceRecord(curlStrength: behavior.curlStrength * side, curlScale: curlScale, vortex: behavior.vortex)
        let bindings = Pass.bindings(
            buffers: [.buffer(state.current), .value(uniforms), .buffer(state.liveIndices), .buffer(indirect.buffer, offset: indirect.offset), .value(emission), .value(forces)]
                + [state.previous.map { Pass.Argument.buffer($0) }].compactMap(\.self))
        let flockBindings = Dictionary(uniqueKeysWithValues: company.enumerated().map { (Pass.Binding.buffer($0.offset + 7), $0.element) })
        let step = Pass(Self.stepFunction, bindings: bindings.merging(flockBindings) { _, value in value }, library: .bundle(EffectLibrary.bundle), constants: behavior.constants, grid: particles)
        try EffectLibrary.encode([step], into: &graph, label: "Effects.ParticleStep")
        let renderTable = try graph.argumentTable(buffers: [
            .buffer(state.current), targetExtent.binding, .buffer(state.liveIndices), paletteColors.binding, paletteRanges.binding, paletteCount.binding, try graph.scratch.allocate(rendering).binding
        ])
        let intermediate =
            try destination.usage.contains(.renderTarget)
            ? nil : session.makeTexture(width: destination.width, height: destination.height, pixelFormat: destination.pixelFormat, label: "Effects.ParticleRender", usage: .renderTarget)
        let descriptor = MTL4RenderPassDescriptor.color(intermediate ?? destination, load: .clear)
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

    private static func neighbors(
        of particles: any MTLBuffer, count: Int, extent: SIMD2<Float>, flock: Dynamics.Flocking, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> [Pass.Argument] {
        let side = extent.min()
        let radius = flock.radius * side
        let separation = flock.separation * side * side
        try RenderingError.require([radius, separation, flock.alignment, flock.cohesion].allSatisfy(\.isFinite), .parameters)
        let cellSize = max(radius, (extent.x * extent.y / Float(4 * count)).squareRoot(), 1)
        let size = SIMD2<UInt32>((extent / cellSize).rounded(.up))
        let (points, neighbors) = try session.resources(of: Dynamics.Flocking.self, for: count, in: graph) { allocator throws(RenderingError) in
            (try allocator.buffer(of: SIMD2<Float>.self, count: count, label: "Effects.ParticlePoints"), try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Effects.ParticleNeighbors"))
        }
        let grid = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        try EffectLibrary.encode([EffectLibrary.pass(pointsFunction, buffers: [.buffer(particles), .buffer(points)], grid: grid)], into: &graph)
        let cells = try SpatialCellIndex.encode(points: points, count: count, cellSize: cellSize, size: size, into: &graph, session: session)
        try EffectLibrary.encode([EffectLibrary.pass(neighborsFunction, buffers: [.buffer(particles), .buffer(cells.indices), .buffer(neighbors)], grid: grid)], into: &graph)
        return [
            .value(ParticleFlockRecord(radius: radius, separation: separation, alignment: flock.alignment, cohesion: flock.cohesion, grid: size, cellSize: cellSize)), .buffer(neighbors),
            .buffer(cells.offsets)
        ]
    }
}
