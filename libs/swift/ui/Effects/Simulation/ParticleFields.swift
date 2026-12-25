internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct TrailAgents: Equatable, Sendable {
    private struct State: Sendable {
        let agents: any MTLBuffer
        let deposits: any MTLBuffer
        let trail: any MTLTexture
        let next: any MTLTexture
        let seeds: any MTLBuffer
    }

    public var count: Int
    public var seed: UInt32
    public var sensorDistance: Float
    public var sensorAngle: Float
    public var turnRate: Float
    public var angularDiffusion: Float
    public var speed: Float
    public var foodWeight: Float
    public var depositRate: Float
    public var decay: Float
    public var diffusion: Float
    public var diffusionRadius: Float
    public var starts: Scatter?

    public init(
        count: Int, seed: UInt32 = 0, sensorDistance: Float = 8.0 / 1080, sensorAngle: Float = .pi / 4, turnRate: Float = 12, speed: Float = 48.0 / 1080, foodWeight: Float = 1,
        depositRate: Float = 10, decay: Float = 0.6, diffusion: Float = 7, diffusionRadius: Float = 1.0 / 1080,
        starts: Scatter? = Scatter(spacing: 0.24, size: 0.018, density: 0.6, evenness: 0.2, levels: 2, growth: 0.65), angularDiffusion: Float = 0
    ) {
        self.count = count
        self.seed = seed
        self.sensorDistance = sensorDistance
        self.sensorAngle = sensorAngle
        self.turnRate = turnRate
        self.angularDiffusion = angularDiffusion
        self.speed = speed
        self.foodWeight = foodWeight
        self.depositRate = depositRate
        self.decay = decay
        self.diffusion = diffusion
        self.diffusionRadius = diffusionRadius
        self.starts = starts
    }

    public func encode(
        food: any MTLTexture, destination: any MTLTexture, ink: SIMD4<Float>, frame: UInt32, deltaTime: Float, session: ComputeEffectSession, into graph: inout PassGraph,
        context: EffectContext = .idle
    ) throws(RenderingError) {
        let width = destination.width
        let height = destination.height
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [food], device: device)
        try RenderingError.require(starts?.pictures.isEmpty != false, .requiredInput)
        let scalar = [sensorDistance, sensorAngle, turnRate, angularDiffusion, speed, foodWeight, depositRate, decay, diffusion, diffusionRadius, deltaTime]
        try RenderingError.require(
            1...min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && width * height <= Int(UInt32.max)
                && scalar.allSatisfy { value in value.isFinite && value >= 0 }, .parameters)
        let side = Double(min(width, height))
        let elapsed = Double(deltaTime)
        let sensing = SIMD4(Float(Double(sensorDistance) * side), sensorAngle, Float(Double(turnRate) * elapsed), foodWeight)
        let maximumDeposit = Float(min(Int(UInt32.max) / count, 1 << (Float.significandBitCount + 1)))
        let angularStep = Float((6 * Double(angularDiffusion) * elapsed).squareRoot())
        let motion = SIMD4(Float(Double(speed) * side * elapsed), Float(min(Double(depositRate) * elapsed, Double(maximumDeposit))), maximumDeposit, angularStep)
        let relaxation = SIMD3(exp(-decay * deltaTime), -expm1(-diffusion * deltaTime), Float(Double(diffusionRadius) * side))
        try RenderingError.require(sensing.x.isFinite && sensing.z.isFinite && motion.x.isFinite && relaxation.z.isFinite, .parameters)
        let start = starts?.record(at: 0) ?? ScatterRecord()
        let cache = try session.resources(of: State.self, for: (width, height, count, seed, Data(elements: [start])), in: graph) { allocator throws(RenderingError) in
            State(
                agents: try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Trails.Agents"),
                deposits: try allocator.buffer(of: UInt32.self, count: width * height, label: "Trails.Deposits"),
                trail: try allocator.texture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.History"),
                next: try allocator.texture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.Next"),
                seeds: try allocator.seedArguments(MTLSize(width: count, height: 1, depth: 1), MTLSize(width: width, height: height, depth: 1), label: "Trails.Seeds"))
        }
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let stepKey = SIMD2(seed, frame)
        let passes = [
            EffectLibrary.seed("trail_agents_seed", arguments: cache.seeds, textures: [food], buffers: [.buffer(cache.agents), .value(seed), .value(starts?.record(at: context.time) ?? start)]),
            EffectLibrary.seed("field_zero", arguments: cache.seeds, record: 1, textures: [cache.trail]), Pass.fill(cache.deposits, range: 0..<cache.deposits.length, value: 0),
            EffectLibrary.pass(
                "trail_agents", textures: [cache.trail, food], buffers: [.buffer(cache.agents), .buffer(cache.deposits), .value(sensing), .value(motion), .value(stepKey)], grid: points),
            EffectLibrary.pass("trail_agents_diffuse", textures: [destination, cache.next, cache.trail], buffers: [.buffer(cache.deposits), .value(relaxation), .value(ink)])
        ]
        try EffectLibrary.encode(passes, into: &graph, retiring: cache.seeds, preserving: [(cache.next, cache.trail)])
    }
}

public struct LiquidParticles: Equatable, Sendable {
    private struct State: Sendable {
        let particles: any MTLBuffer
        let masses: any MTLBuffer
        let grid: any MTLTexture
        let seeds: any MTLBuffer
    }

    public var count: Int
    public var seed: UInt32
    public var cellSize: Float
    public var spawn: SIMD4<Float>
    public var gravity: SIMD2<Float>
    public var restDensity: Float
    public var pressure: Float
    public var viscosity: Float
    public var restitution: Float
    public var maximumSpeed: Float
    public var lightDirection: SIMD3<Float>
    public var roughness: Float

    public init(
        count: Int, spawn: SIMD4<Float>, cellSize: Float = 8.0 / 1080, gravity: SIMD2<Float> = SIMD2(0, 500.0 / 1080), restDensity: Float = 3, pressure: Float = 36.0 / (1080 * 1080),
        viscosity: Float = 0.14, restitution: Float = 0.24, maximumSpeed: Float = 320.0 / 1080, seed: UInt32 = 0, lightDirection: SIMD3<Float> = SIMD3(0.25, -0.25, 1),
        roughness: Float = Float(1.0 / 13).squareRoot()
    ) {
        self.count = count
        self.spawn = spawn
        self.cellSize = cellSize
        self.gravity = gravity
        self.restDensity = restDensity
        self.pressure = pressure
        self.viscosity = viscosity
        self.restitution = restitution
        self.maximumSpeed = maximumSpeed
        self.seed = seed
        self.lightDirection = lightDirection
        self.roughness = roughness
    }

    public func encode(
        source: any MTLTexture, container: any MTLTexture, destination: any MTLTexture, deltaTime: Float, tint: SIMD4<Float>, refraction: Float, session: ComputeEffectSession,
        into graph: inout PassGraph, highlight: Float = 0.2, substeps: UInt8 = 2
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [source, container], device: device)
        let scalar = [
            spawn.x, spawn.y, spawn.z, spawn.w, gravity.x, gravity.y, restDensity, pressure, viscosity, restitution, maximumSpeed, cellSize, deltaTime, refraction, highlight, lightDirection.x,
            lightDirection.y, lightDirection.z, roughness
        ]
        try RenderingError.require(
            cellSize > 0 && 1...min(Int(Int32.max) / liquidMassUnits, device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && restDensity > 0 && maximumSpeed > 0 && deltaTime >= 0
                && pressure >= 0 && spawn.z > 0 && spawn.w > 0 && roughness > 0 && roughness <= 1 && substeps > 0 && scalar.allSatisfy(\.isFinite), .parameters)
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
        let lamp = MaterialLighting.Light(direction: simd_length_squared(lightDirection) > 0 ? lightDirection : SIMD3(0, 0, 1), intensity: max(0, highlight))
        let absorbed = (SIMD3(tint.x, tint.y, tint.z) - 1).clamped(lowerBound: SIMD3(repeating: -.greatestFiniteMagnitude), upperBound: .zero) * (tint.w * restDensity)
        let body = MaterialLighting(roughness: roughness, environment: 0, lights: [lamp]).glass(
            in: .idle, lens: LensGlass(curve: dielectric_water.index, index: 0, spread: 0), transmission: .init(transmittance: SIMD3(exp(absorbed.x), exp(absorbed.y), exp(absorbed.z)), recessOpacity: 0),
            thickness: refraction * side)
        let surface = LiquidSurfaceRecord(glass: body.record, cell: scale.x, restDensity: restDensity, onset: 0.4)
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let seedPoints = EffectLibrary.seed("liquid_particles_seed", arguments: cache.seeds, buffers: [.buffer(cache.particles), .value(spawn * side), .value(seed)])
        let accumulate = [
            Pass.fill(cache.masses, range: 0..<cache.masses.length, value: 0),
            EffectLibrary.pass("liquid_grid_scatter", buffers: [.buffer(cache.particles), .buffer(cache.masses), .value(size), .value(scale)], grid: points),
            EffectLibrary.pass("liquid_grid_density", textures: [cache.grid], buffers: [.buffer(cache.masses), .value(scale), .value(restDensity)])
        ]
        let step = EffectLibrary.pass("liquid_particles", textures: [cache.grid, container], buffers: [.buffer(cache.particles), .value(scale), .value(solver), .value(gravity * side)], grid: points)
        let draw = EffectLibrary.pass("liquid_particles_surface", textures: [destination, cache.grid, source], buffers: [.value(surface), .bytes(Array(body.lamps.isEmpty ? Data(count: MemoryLayout<FinishLightRecord>.stride) : body.lamps))])
        try EffectLibrary.encode([seedPoints] + Array(repeating: accumulate + [step], count: Int(substeps)).joined() + accumulate + [draw], into: &graph, retiring: cache.seeds)
    }
}
