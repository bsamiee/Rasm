internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct TrailAgents: Equatable, Sendable {
    public var count: Int
    public var seed: UInt32
    public var sensorDistance: Float
    public var sensorAngle: Float
    public var turnRate: Float
    public var speed: Float
    public var foodWeight: Float
    public var depositRate: Float
    public var decay: Float
    public var diffusion: Float

    public init(
        count: Int, seed: UInt32 = 0, sensorDistance: Float = 8, sensorAngle: Float = .pi / 4, turnRate: Float = 12, speed: Float = 48, foodWeight: Float = 1, depositRate: Float = 10,
        decay: Float = 0.6, diffusion: Float = 7
    ) {
        self.count = count
        self.seed = seed
        self.sensorDistance = sensorDistance
        self.sensorAngle = sensorAngle
        self.turnRate = turnRate
        self.speed = speed
        self.foodWeight = foodWeight
        self.depositRate = depositRate
        self.decay = decay
        self.diffusion = diffusion
    }

    private struct State: Sendable {
        let agents: any MTLBuffer
        let deposits: any MTLBuffer
        let trail: any MTLTexture
        let next: any MTLTexture
        let initialized: any MTLBuffer
    }

    // --- [ENCODING]

    public func encode(
        food: any MTLTexture, destination: any MTLTexture, ink: SIMD4<Float>, frame: UInt32, deltaTime: Float, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let width = destination.width
        let height = destination.height
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [food], device: device)
        let scalar = [sensorDistance, sensorAngle, turnRate, speed, foodWeight, depositRate, decay, diffusion, deltaTime]
        try RenderingError.require(
            1...min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && width * height <= Int(UInt32.max)
                && scalar.allSatisfy { value in value.isFinite && value >= 0 }, .parameters)
        let cache = try session.resources(of: State.self, for: (width, height, count, seed), in: graph) { () throws(RenderingError) in
            State(
                agents: try session.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate, label: "Trails.Agents"),
                deposits: try session.makeBuffer(length: width * height * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Trails.Deposits"),
                trail: try session.makeTexture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.History"),
                next: try session.makeTexture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.Next"), initialized: try session.initializationMarker(label: "Trails.Initialized"))
        }
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let extent = SIMD2(Float(width), Float(height))
        let sensing = SIMD4(sensorDistance, sensorAngle, turnRate * deltaTime, foodWeight)
        let quantized = min((4096 * depositRate * deltaTime).rounded(.down), Float(min(Int(UInt32.max) / count, 1 << 24)))
        let motion = SIMD2(speed * deltaTime, quantized)
        let stepKey = SIMD2(seed, frame)
        let relaxation = SIMD2(exp(-decay * deltaTime), 1 - exp(-diffusion * deltaTime))
        let passes = [
            EffectLibrary.pass("trail_agents_seed", buffers: [.buffer(cache.agents), .buffer(cache.initialized), .value(extent), .value(seed)], grid: points),
            EffectLibrary.pass("field_zero", textures: [cache.trail], buffers: [.buffer(cache.initialized)]),
            EffectLibrary.pass("cell_sort_clear", buffers: [.buffer(cache.deposits)], grid: .threads(MTLSize(width: width * height, height: 1, depth: 1))),
            EffectLibrary.pass(
                "trail_agents", textures: [cache.trail, food], buffers: [.buffer(cache.agents), .buffer(cache.deposits), .value(sensing), .value(motion), .value(stepKey)], grid: points),
            EffectLibrary.pass("trail_agents_diffuse", textures: [cache.next, cache.trail], buffers: [.buffer(cache.deposits), .value(relaxation)]),
            EffectLibrary.pass("trail_agents_ink", textures: [destination, cache.next], buffers: [.value(ink)])
        ]
        try EffectLibrary.encode(passes, into: &graph, marking: cache.initialized, preserving: [(cache.next, cache.trail)])
    }
}

public struct LiquidParticles: Equatable, Sendable {
    public var count: Int
    public var seed: UInt32
    public var cellSize: Int
    public var spawnPixels: SIMD4<Float>
    public var gravity: SIMD2<Float>
    public var restDensity: Float
    public var pressure: Float
    public var viscosity: Float
    public var restitution: Float
    public var maximumSpeed: Float

    public init(
        count: Int, spawnPixels: SIMD4<Float>, cellSize: Int = 8, gravity: SIMD2<Float> = SIMD2(0, 500), restDensity: Float = 3, pressure: Float = 36, viscosity: Float = 0.14,
        restitution: Float = 0.24, maximumSpeed: Float = 320, seed: UInt32 = 0
    ) {
        self.count = count
        self.spawnPixels = spawnPixels
        self.cellSize = cellSize
        self.gravity = gravity
        self.restDensity = restDensity
        self.pressure = pressure
        self.viscosity = viscosity
        self.restitution = restitution
        self.maximumSpeed = maximumSpeed
        self.seed = seed
    }

    private struct State: Sendable {
        let particles: any MTLBuffer
        let masses: any MTLBuffer
        let grid: any MTLTexture
        let initialized: any MTLBuffer
    }

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, container: any MTLTexture, destination: any MTLTexture, deltaTime: Float, tint: SIMD4<Float>, refraction: Float, session: ComputeEffectSession,
        into graph: inout PassGraph, highlight: Float = 0.2
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [source, container], device: device)
        let scalar = [spawnPixels.x, spawnPixels.y, spawnPixels.z, spawnPixels.w, gravity.x, gravity.y, restDensity, pressure, viscosity, restitution, maximumSpeed, deltaTime, refraction, highlight]
        try RenderingError.require(
            cellSize > 0 && 1...min(Int(Int32.max) / 514, device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && restDensity > 0 && maximumSpeed > 0 && deltaTime >= 0 && pressure >= 0
                && spawnPixels.z > 0 && spawnPixels.w > 0 && scalar.allSatisfy(\.isFinite), .parameters)
        let width = (destination.width - 1) / cellSize + 1
        let height = (destination.height - 1) / cellSize + 1
        let gridEntries = width * height * 3
        try RenderingError.require(gridEntries <= Int(UInt32.max), .capacity(gridEntries, limit: Int(UInt32.max)))
        let shape = (destination.width, destination.height, cellSize, count, seed, spawnPixels)
        let cache = try session.resources(of: State.self, for: shape, in: graph) { () throws(RenderingError) in
            State(
                particles: try session.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate, label: "Liquid.Particles"),
                masses: try session.makeBuffer(length: gridEntries * MemoryLayout<Int32>.stride, options: .storageModePrivate, label: "Liquid.Masses"),
                grid: try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Liquid.Grid"), initialized: try session.initializationMarker(label: "Liquid.Initialized")
            )
        }
        let size = SIMD2(UInt32(width), UInt32(height))
        let scale = SIMD2(Float(cellSize), maximumSpeed)
        let dt = min(deltaTime * 0.5, Float(cellSize) / maximumSpeed)
        let solver = SIMD4(dt, pressure, min(max(0, viscosity), 1), min(max(0, restitution), 1))
        let optical = SIMD4(Float(cellSize), restDensity, refraction, max(0, highlight))
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let seedPoints = EffectLibrary.pass("liquid_particles_seed", buffers: [.buffer(cache.particles), .buffer(cache.initialized), .value(spawnPixels), .value(seed)], grid: points)
        let accumulate = [
            EffectLibrary.pass("cell_sort_clear", buffers: [.buffer(cache.masses)], grid: .threads(MTLSize(width: gridEntries, height: 1, depth: 1))),
            EffectLibrary.pass("liquid_grid_scatter", buffers: [.buffer(cache.particles), .buffer(cache.masses), .value(size), .value(scale)], grid: points),
            EffectLibrary.pass("liquid_grid_density", textures: [cache.grid], buffers: [.buffer(cache.masses), .value(scale), .value(restDensity)])
        ]
        let step = EffectLibrary.pass("liquid_particles", textures: [cache.grid, container], buffers: [.buffer(cache.particles), .value(scale), .value(solver), .value(gravity)], grid: points)
        let draw = EffectLibrary.pass("liquid_particles_surface", textures: [destination, cache.grid, source], buffers: [.value(tint), .value(optical)])
        try EffectLibrary.encode([seedPoints] + accumulate + [step] + accumulate + [step] + accumulate + [draw], into: &graph, marking: cache.initialized)
    }
}
