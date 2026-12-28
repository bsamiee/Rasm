internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LiquidParticles: Sendable {
    private static let massUnits: Float = 512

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
    public var onset: Float = 0.5
    public var body: LayerBody = LayerBody(
        outline: .picture, surface: LayerSurface(profile: LayerProfile(rise: 12, width: 12), material: .glass(dielectric_water, dispersion: 0), backing: LayerBacking(thickness: 12)))

    public func encode(
        source: any MTLTexture, container: any MTLTexture, destination: any MTLTexture, deltaTime: Float, session: ComputeEffectSession, into graph: inout PassGraph, substeps: UInt8 = 2,
        context: EffectContext = .idle
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.requireExtent(of: [source, container])
        let scalar = [spawn.x, spawn.y, spawn.z, spawn.w, gravity.x, gravity.y, restDensity, pressure, viscosity, restitution, maximumSpeed, cellSize, deltaTime]
        try RenderingError.require(
            cellSize > 0 && 1...min(Int(Int32.max) / Int(Self.massUnits), device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && restDensity > 0 && maximumSpeed > 0
                && deltaTime >= 0 && pressure >= 0 && spawn.z > 0 && spawn.w > 0 && substeps > 0 && scalar.allSatisfy(\.isFinite), .parameters)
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
        let scale = SIMD3(Float(cell), maximumSpeed * side, Self.massUnits)
        let dt = min(deltaTime / Float(substeps), scale.x / scale.y)
        let solver = SIMD4(dt, pressure * side * side, min(max(0, viscosity), 1), min(max(0, restitution), 1))
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let seedPoints = EffectLibrary.seed("liquid_particles_seed", arguments: cache.seeds, buffers: [.buffer(cache.particles), .value(spawn * side), .value(seed)])
        let accumulate = [
            Pass.fill(cache.masses, range: 0..<cache.masses.length, value: 0),
            EffectLibrary.pass("liquid_grid_scatter", buffers: [.buffer(cache.particles), .buffer(cache.masses), .value(size), .value(scale)], grid: points),
            EffectLibrary.pass("liquid_grid_density", textures: [cache.grid], buffers: [.buffer(cache.masses), .value(scale), .value(restDensity)])
        ]
        let step = EffectLibrary.pass("liquid_particles", textures: [cache.grid, container], buffers: [.buffer(cache.particles), .value(scale), .value(solver), .value(gravity * side)], grid: points)
        let contour = try graph.effectTexture(like: destination, format: .r16Float, label: "Liquid.Outline")
        let outline = SIMD3(scale.x, min(max(onset, 0), 1) * restDensity, Float(context.pixelLength))
        let drawn = EffectLibrary.pass("liquid_particles_outline", textures: [contour, cache.grid], buffers: [.value(outline)])
        try EffectLibrary.encode([seedPoints] + Array(repeating: accumulate + [step], count: Int(substeps)).joined() + accumulate + [drawn], into: &graph, retiring: cache.seeds)
        try body.encode(EffectTextures(source: source, picture: contour, destination: destination, session: session), in: EffectFrame(covering: destination, context: context), into: &graph)
    }
}
