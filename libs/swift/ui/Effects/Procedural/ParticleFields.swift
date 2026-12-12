public import Encoding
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
    ) throws(DomainError<MetalPipelineReason>) {
        let width = destination.width
        let height = destination.height
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [food], device: device)
        let scalar = [sensorDistance, sensorAngle, turnRate, speed, foodWeight, depositRate, decay, diffusion, deltaTime]
        try requireProcedural(
            1...min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && width * height <= Int(UInt32.max)
                && scalar.allSatisfy { value in value.isFinite && value >= 0 }, subject: "Trail agents")
        let cache = try session.resources(of: State.self, for: (width, height, count, seed), by: ==, on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
            State(
                agents: try session.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate, label: "Trails.Agents"),
                deposits: try session.makeBuffer(length: width * height * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Trails.Deposits"),
                trail: try session.makeTexture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.History"),
                next: try session.makeTexture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.Next"), initialized: try session.initializationMarker(label: "Trails.Initialized"))
        }
        let points = MTLSize(width: count, height: 1, depth: 1)
        let extent = try graph.scratch.allocate(SIMD2(Float(width), Float(height))).gpuAddress
        let entropy = try graph.scratch.allocate(seed).gpuAddress
        let sensing = try graph.scratch.allocate(SIMD4(sensorDistance, sensorAngle, turnRate * deltaTime, foodWeight)).gpuAddress
        let quantized = min((4096 * depositRate * deltaTime).rounded(.down), Float(min(Int(UInt32.max) / count, 1 << 24)))
        let motion = try graph.scratch.allocate(SIMD2(speed * deltaTime, quantized)).gpuAddress
        let stepKey = try graph.scratch.allocate(SIMD2(seed, frame)).gpuAddress
        let relaxation = try graph.scratch.allocate(SIMD2(exp(-decay * deltaTime), 1 - exp(-diffusion * deltaTime))).gpuAddress
        let tint = try graph.scratch.allocate(ink).gpuAddress
        let passes = [
            ProceduralDispatch(
                "trail_agents_seed", textures: [], buffers: [.buffer(cache.agents), .buffer(cache.initialized), .address(extent), .address(entropy)], reads: [cache.initialized],
                writes: [cache.agents], grid: points), ProceduralDispatch("field_zero", output: cache.trail, buffers: [.buffer(cache.initialized)], reads: [cache.initialized]),
            ProceduralDispatch("cell_sort_clear", textures: [], buffers: [.buffer(cache.deposits)], reads: [], writes: [cache.deposits], grid: MTLSize(width: width * height, height: 1, depth: 1)),
            ProceduralDispatch(
                "trail_agents", textures: [cache.trail, food], buffers: [.buffer(cache.agents), .buffer(cache.deposits), .address(sensing), .address(motion), .address(stepKey)],
                reads: [cache.agents, cache.deposits, cache.trail, food], writes: [cache.agents, cache.deposits], grid: points),
            ProceduralDispatch("trail_agents_diffuse", output: cache.next, inputs: [cache.trail], buffers: [.buffer(cache.deposits), .address(relaxation)], reads: [cache.deposits]),
            ProceduralDispatch("field_copy", output: cache.trail, inputs: [cache.next]), ProceduralDispatch("trail_agents_ink", output: destination, inputs: [cache.next], buffers: [.address(tint)])
        ]
        try ProceduralDispatch.encode(passes, into: &graph, marking: cache.initialized)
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
    ) throws(DomainError<MetalPipelineReason>) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [source, container], device: device)
        let scalar = [spawnPixels.x, spawnPixels.y, spawnPixels.z, spawnPixels.w, gravity.x, gravity.y, restDensity, pressure, viscosity, restitution, maximumSpeed, deltaTime, refraction, highlight]
        try requireProcedural(
            cellSize > 0 && 1...min(Int(Int32.max) / 514, device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && restDensity > 0 && maximumSpeed > 0 && deltaTime >= 0 && pressure >= 0
                && spawnPixels.z > 0 && spawnPixels.w > 0 && scalar.allSatisfy(\.isFinite), subject: "Liquid particles")
        let width = (destination.width - 1) / cellSize + 1
        let height = (destination.height - 1) / cellSize + 1
        let gridEntries = width * height * 3
        try requireProcedural(gridEntries <= Int(UInt32.max), subject: "Liquid grid")
        let shape = (destination.width, destination.height, cellSize, count, seed, spawnPixels)
        let cache = try session.resources(of: State.self, for: shape, by: ==, on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
            State(
                particles: try session.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate, label: "Liquid.Particles"),
                masses: try session.makeBuffer(length: gridEntries * MemoryLayout<Int32>.stride, options: .storageModePrivate, label: "Liquid.Masses"),
                grid: try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Liquid.Grid"), initialized: try session.initializationMarker(label: "Liquid.Initialized")
            )
        }
        let spawn = try graph.scratch.allocate(spawnPixels).gpuAddress
        let entropy = try graph.scratch.allocate(seed).gpuAddress
        let size = try graph.scratch.allocate(SIMD2(UInt32(width), UInt32(height))).gpuAddress
        let scale = try graph.scratch.allocate(SIMD2(Float(cellSize), maximumSpeed)).gpuAddress
        let density = try graph.scratch.allocate(restDensity).gpuAddress
        let dt = min(deltaTime * 0.5, Float(cellSize) / maximumSpeed)
        let solver = try graph.scratch.allocate(SIMD4(dt, pressure, min(max(0, viscosity), 1), min(max(0, restitution), 1))).gpuAddress
        let weight = try graph.scratch.allocate(gravity).gpuAddress
        let color = try graph.scratch.allocate(tint).gpuAddress
        let optical = try graph.scratch.allocate(SIMD4(Float(cellSize), restDensity, refraction, max(0, highlight))).gpuAddress
        let points = MTLSize(width: count, height: 1, depth: 1)
        let seedPoints = ProceduralDispatch(
            "liquid_particles_seed", textures: [], buffers: [.buffer(cache.particles), .buffer(cache.initialized), .address(spawn), .address(entropy)], reads: [cache.initialized],
            writes: [cache.particles], grid: points)
        let accumulate = [
            ProceduralDispatch("cell_sort_clear", textures: [], buffers: [.buffer(cache.masses)], reads: [], writes: [cache.masses], grid: MTLSize(width: gridEntries, height: 1, depth: 1)),
            ProceduralDispatch(
                "liquid_grid_scatter", textures: [], buffers: [.buffer(cache.particles), .buffer(cache.masses), .address(size), .address(scale)], reads: [cache.particles, cache.masses],
                writes: [cache.masses], grid: points),
            ProceduralDispatch("liquid_grid_density", output: cache.grid, buffers: [.buffer(cache.masses), .address(scale), .address(density)], reads: [cache.masses])
        ]
        let step = ProceduralDispatch(
            "liquid_particles", textures: [cache.grid, container], buffers: [.buffer(cache.particles), .address(scale), .address(solver), .address(weight)],
            reads: [cache.particles, cache.grid, container], writes: [cache.particles], grid: points)
        let draw = ProceduralDispatch("liquid_particles_surface", output: destination, inputs: [cache.grid, source], buffers: [.address(color), .address(optical)])
        try ProceduralDispatch.encode([seedPoints] + accumulate + [step] + accumulate + [step] + accumulate + [draw], into: &graph, marking: cache.initialized)
    }
}
