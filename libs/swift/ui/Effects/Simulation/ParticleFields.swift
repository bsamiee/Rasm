internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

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
