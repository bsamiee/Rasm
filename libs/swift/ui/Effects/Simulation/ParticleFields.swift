internal import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TrailAgents: Equatable, Sendable {
    private struct State: Sendable {
        let agents: any MTLBuffer
        let deposits: any MTLBuffer
        let trails: [any MTLTexture]
    }

    public var count: Int
    public var seed: UInt32 = 0
    public var sensorDistance: Float = 8.0 / 1080
    public var sensorAngle: Float = .pi / 4
    public var turnRate: Float = 12
    public var speed: Float = 48.0 / 1080
    public var foodWeight: Float = 1
    public var depositRate: Float = 10
    public var decay: Float = 0.6
    public var diffusion: Float = 7
    public var diffusionRadius: Float = 1.0 / 1080
    public var starts: Scatter? = Scatter(spacing: 0.24, size: 0.018, density: 0.6, evenness: 0.2, levels: 2, growth: 0.65)
    public var angularDiffusion: Float = 0
    public var clock: SimulationClock = .init()

    public func encode(
        food: any MTLTexture, destination: any MTLTexture, ink: SIMD4<Float>, session: ComputeEffectSession, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) {
        let width = destination.width
        let height = destination.height
        let device = graph.commandQueue.device
        try destination.requireExtent(of: [food])
        try RenderingError.require(starts?.pictures(in: CGSize(width: width, height: height)).isEmpty != false, .requiredInput)
        let scalar = [sensorDistance, sensorAngle, turnRate, angularDiffusion, speed, foodWeight, depositRate, decay, diffusion, diffusionRadius]
        try RenderingError.require(
            1...min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && width * height <= Int(UInt32.max)
                && scalar.allSatisfy { value in value.isFinite && value >= 0 }, .parameters)
        let (state, last, isAdvanced) = try session.evolve(
            Self.self, for: (width, height, count, seed, starts), clock: clock, in: frame, into: &graph,
            make: { allocator throws(RenderingError) in
                State(
                    agents: try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Trails.Agents"),
                    deposits: try allocator.buffer(of: UInt32.self, count: width * height, label: "Trails.Deposits"),
                    trails: try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.History") })
            },
            step: { state, step, graph throws(RenderingError) in
                try EffectLibrary.encode(passes(of: step, on: state, food: food, destination: destination, ink: ink), into: &graph, label: "Effects.TrailAgents")
            })
        switch isAdvanced && last.index > 0 {
        case true: ()
        case false:
            let present = Self.spread(from: last.index, on: state, into: destination, relaxation: SIMD3(1, 0, 0), ink: ink)
            try EffectLibrary.encode([Self.cleared(state.deposits), present], into: &graph, label: "Effects.TrailAgents")
        }
    }

    private static func cleared(_ deposits: any MTLBuffer) -> Pass { Pass.fill(deposits, range: 0..<deposits.length, value: 0) }

    private static func spread(from index: Int, on state: State, into destination: any MTLTexture, relaxation: SIMD3<Float>, ink: SIMD4<Float>) -> Pass {
        EffectLibrary.pass(
            "trail_agents_diffuse", textures: [destination, state.trails[(index + 1) % 2], state.trails[index % 2]], buffers: [.buffer(state.deposits), .value(relaxation), .value(ink)])
    }

    private func passes(of step: SimulationStep, on state: State, food: any MTLTexture, destination: any MTLTexture, ink: SIMD4<Float>) throws(RenderingError) -> [Pass] {
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        switch step.index {
        case 0:
            return [
                EffectLibrary.pass(
                    "trail_agents_seed", textures: [food], buffers: [.buffer(state.agents), .value(seed), .value(starts?.record(at: step.time) ?? shader_scatter())], grid: points),
                EffectLibrary.pass("field_zero", textures: [state.trails[0]])
            ]
        default:
            let side = Double(min(destination.width, destination.height))
            let sensing = SIMD4(Float(Double(sensorDistance) * side), sensorAngle, Float(Double(turnRate) * step.seconds), foodWeight)
            let maximumDeposit = Float(min(Int(UInt32.max) / count, 1 << (Float.significandBitCount + 1)))
            let angularStep = Float((6 * Double(angularDiffusion) * step.seconds).squareRoot())
            let motion = SIMD4(Float(Double(speed) * side * step.seconds), Float(min(Double(depositRate) * step.seconds, Double(maximumDeposit))), maximumDeposit, angularStep)
            let relaxation = SIMD3(Float(exp(-Double(decay) * step.seconds)), Float(-expm1(-Double(diffusion) * step.seconds)), Float(Double(diffusionRadius) * side))
            try RenderingError.require(sensing.x.isFinite && sensing.z.isFinite && motion.x.isFinite && angularStep.isFinite && relaxation.z.isFinite, .parameters)
            let key = SIMD2(seed, UInt32(truncatingIfNeeded: step.index))
            return [
                Self.cleared(state.deposits),
                EffectLibrary.pass(
                    "trail_agents", textures: [state.trails[(step.index - 1) % 2], food],
                    buffers: [.buffer(state.agents), .buffer(state.deposits), .value(sensing), .value(motion), .value(key)], grid: points),
                Self.spread(from: step.index - 1, on: state, into: destination, relaxation: relaxation, ink: ink)
            ]
        }
    }
}

@MemberwiseInit(.public) public struct LiquidParticles: Equatable, Sendable {
    private struct State: Sendable {
        let particles: any MTLBuffer
        let masses: any MTLBuffer
        let grid: any MTLTexture
        let seeds: any MTLBuffer
    }

    public var count: Int
    public var spawn: SIMD4<Float>
    public var cellSize: Float = 8.0 / 1080
    public var gravity: SIMD2<Float> = SIMD2(0, 500.0 / 1080)
    public var restDensity: Float = 3
    public var pressure: Float = 36.0 / (1080 * 1080)
    public var viscosity: Float = 0.14
    public var restitution: Float = 0.24
    public var maximumSpeed: Float = 320.0 / 1080
    public var seed: UInt32 = 0
    public var lightDirection: SIMD3<Float> = SIMD3(0.25, -0.25, 1)
    public var roughness: Float = Float(1.0 / 13).squareRoot()
    public var environment: Float = 0.36
    public var onset: Float = 0.5
    public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_water.index, index: 0, spread: 0)

    public func encode(
        source: any MTLTexture, container: any MTLTexture, destination: any MTLTexture, deltaTime: Float, tint: SIMD4<Float>, refraction: Float, session: ComputeEffectSession,
        into graph: inout PassGraph, highlight: Float = 0.2, substeps: UInt8 = 2
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.requireExtent(of: [source, container])
        let scalar = [
            spawn.x, spawn.y, spawn.z, spawn.w, gravity.x, gravity.y, restDensity, pressure, viscosity, restitution, maximumSpeed, cellSize, deltaTime, refraction, highlight, lightDirection.x,
            lightDirection.y, lightDirection.z, roughness
        ]
        try RenderingError.require(
            cellSize > 0 && 1...min(Int(Int32.max) / shader_liquid_mass_units, device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && restDensity > 0 && maximumSpeed > 0
                && deltaTime >= 0 && pressure >= 0 && spawn.z > 0 && spawn.w > 0 && roughness > 0 && roughness <= 1 && substeps > 0 && scalar.allSatisfy(\.isFinite), .parameters)
        try RenderingError.require(substeps <= 64, .capacity(Int(substeps), limit: 64))
        let side = Float(min(destination.width, destination.height))
        let cell = max(1, min(max(destination.width, destination.height), Int(min(cellSize * side, Float(max(destination.width, destination.height))).rounded())))
        let width = (destination.width - 1) / cell + 1
        let height = (destination.height - 1) / cell + 1
        let gridEntries = width * height * SIMD3<Int32>.scalarCount
        try RenderingError.require(gridEntries <= Int(UInt32.max), .capacity(gridEntries, limit: Int(UInt32.max)))
        let shape = (destination.width, destination.height, cell, count, seed, spawn)
        let cache = try session.resources(of: State.self, for: shape, in: graph) { allocator throws(RenderingError) in
            State(
                particles: try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Liquid.Particles"),
                masses: try allocator.buffer(of: Int32.self, count: gridEntries, label: "Liquid.Masses"),
                grid: try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Liquid.Grid"),
                seeds: try allocator.seedArguments(MTLSize(width: count, height: 1, depth: 1), label: "Liquid.Seeds"))
        }
        let size = SIMD2(UInt32(width), UInt32(height))
        let scale = SIMD2(Float(cell), maximumSpeed * side)
        let dt = min(deltaTime / Float(substeps), scale.x / scale.y)
        let solver = SIMD4(dt, pressure * side * side, min(max(0, viscosity), 1), min(max(0, restitution), 1))
        let lamp = MaterialLighting.Light(direction: lightDirection == .zero ? SIMD3(0, 0, 1) : lightDirection, intensity: max(0, highlight) * .pi)
        let depth = max(0, refraction) * side
        let body = MaterialLighting(roughness: roughness, environment: environment, lights: [lamp]).glass(
            in: .idle, lens: glass.held, transmission: .init(transmittance: simd_mix(.one, SIMD3(tint.x, tint.y, tint.z), SIMD3(repeating: min(max(tint.w, 0), 1))), recessOpacity: 0),
            thickness: depth, lift: depth)
        let liquid = shader_liquid_surface(glass: body.record, cell: scale.x, rest_density: restDensity, onset: min(max(onset, 0), 1))
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let seedPoints = EffectLibrary.seed("liquid_particles_seed", arguments: cache.seeds, buffers: [.buffer(cache.particles), .value(spawn * side), .value(seed)])
        let accumulate = [
            Pass.fill(cache.masses, range: 0..<cache.masses.length, value: 0),
            EffectLibrary.pass("liquid_grid_scatter", buffers: [.buffer(cache.particles), .buffer(cache.masses), .value(size), .value(scale)], grid: points),
            EffectLibrary.pass("liquid_grid_density", textures: [cache.grid], buffers: [.buffer(cache.masses), .value(scale), .value(restDensity)])
        ]
        let step = EffectLibrary.pass("liquid_particles", textures: [cache.grid, container], buffers: [.buffer(cache.particles), .value(scale), .value(solver), .value(gravity * side)], grid: points)
        let draw = EffectLibrary.pass("liquid_particles_surface", textures: [destination, cache.grid, source], buffers: [.value(liquid), .bytes(Array(body.lamps), accesses: [])])
        try EffectLibrary.encode([seedPoints] + Array(repeating: accumulate + [step], count: Int(substeps)).joined() + accumulate + [draw], into: &graph, retiring: cache.seeds)
    }
}
