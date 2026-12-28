public import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LiquidParticles: ComputeEffect {
    private static let massUnits: Float = 512

    private struct Grid: Sendable {
        let masses: any MTLBuffer
        let density: any MTLTexture
    }

    public var count: Int
    @Init(label: "in") public var region: CGRect
    public var container: Field? = nil
    public var cellSize: EffectLength = .share(8.0 / 1080)
    public var gravity: SIMD2<Float> = SIMD2(0, 500.0 / 1080)
    public var restDensity: Float = 3
    public var pressure: Float = 36.0 / (1080 * 1080)
    public var viscosity: Float = 0.14
    public var restitution: Float = 0.24
    public var mostDistancePerSecond: EffectLength = .share(320.0 / 1080)
    public var seed: UInt32 = 0
    public var onset: Float = 0.5
    public var body: LayerBody = LayerBody(
        outline: .picture, surface: LayerSurface(profile: LayerProfile(rise: 12, width: 12), material: .glass(dielectric_water, dispersion: 0), backing: LayerBacking(thickness: 12)))
    public var substeps: Int = 2
    public var clock: SimulationClock = .init()
    public var id: Int = 0

    public var drivers: EffectDriver { body.drivers.union([.clock, container?.drivers ?? []]) }
    public var authoredColors: [EffectColor] { body.authoredColors }
    public var withoutTransparency: Self { with { liquid in liquid.body = body.withoutTransparency } }

    // --- [DRAWING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let destination = textures.destination
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let side = extent.min()
        let length = Double(frame.context.pixelLength) * Double(side)
        let (cellShare, maximumSpeed) = (Float(frame.points(cellSize) / length), Float(frame.points(mostDistancePerSecond) / length))
        let sides = extent / side
        let spawn = SIMD4(
            lowHalf: SIMD2(Float(region.minX), Float(region.minY)) * sides, highHalf: SIMD2(Float(region.width), Float(region.height)) * sides)
        let scalar = [spawn.x, spawn.y, spawn.z, spawn.w, gravity.x, gravity.y, restDensity, pressure, viscosity, restitution, maximumSpeed, cellShare, onset]
        try RenderingError.require(
            1...min(Int(Int32.max) / Int(Self.massUnits), destination.device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && scalar.allSatisfy(\.isFinite) && cellShare > 0
                && restDensity > 0 && maximumSpeed > 0 && pressure >= 0 && spawn.z > 0 && spawn.w > 0 && (1...64).contains(substeps), .parameters)
        let cell = min(max(cellShare * side, 1), extent.max())
        let cells = SIMD2<UInt32>((extent / cell).rounded(.up))
        let entries = Int(cells.x) * Int(cells.y) * SIMD3<Int32>.scalarCount
        try RenderingError.require(entries <= Int(UInt32.max), .capacity(entries, limit: Int(UInt32.max)))
        let session = textures.session.shared.instance(id)
        let grid = try session.resources(of: Grid.self, for: (cells.x, cells.y), in: graph) { allocator throws(RenderingError) in
            Grid(
                masses: try allocator.buffer(of: Int32.self, count: entries, label: "Liquid.Masses"),
                density: try allocator.texture(width: Int(cells.x), height: Int(cells.y), pixelFormat: .rgba32Float, label: "Liquid.Grid"))
        }
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let walls = (container ?? .value(-1)).combined(.product, with: .value(1 / (side * Float(frame.context.pixelLength))))
        func gathered(_ particles: any MTLBuffer, before seconds: Float = 0) -> [Pass] {
            let scale = SIMD4(cell / side, maximumSpeed, Self.massUnits, seconds)
            return [
                Pass.fill(grid.masses, range: 0..<grid.masses.length, value: 0),
                EffectLibrary.pass("liquid_grid_scatter", buffers: [.buffer(particles), .buffer(grid.masses), .value(cells), .value(scale)], grid: points),
                EffectLibrary.pass("liquid_grid_density", textures: [grid.density], buffers: [.buffer(grid.masses), .value(scale), .value(restDensity)])
            ]
        }
        let (particles, last, share) = try session.evolve(
            Self.self, for: (count, seed, spawn), clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Liquid.Particles") },
            step: { particles, step, graph throws(RenderingError) in
                switch step.index {
                case 0:
                    let poured = EffectLibrary.pass("liquid_particles_seed", buffers: [.buffer(particles), .value(spawn), .value(seed)], grid: points)
                    try EffectLibrary.encode([poured], into: &graph, label: "Effects.LiquidParticles")
                default:
                    let clearance = try graph.picture(of: walls, over: textures, format: .r16Float, in: frame.at(step.time))
                    let solver = SIMD4(min(Float(step.seconds) / Float(substeps), cell / (side * maximumSpeed)), pressure, viscosity.unit, restitution.unit)
                    let moved = EffectLibrary.pass(
                        "liquid_particles", textures: [grid.density, clearance],
                        buffers: [.buffer(particles), .value(SIMD2(cell / side, maximumSpeed)), .value(solver), .value(gravity)], grid: points)
                    try EffectLibrary.encode(Array(repeating: gathered(particles) + [moved], count: substeps).flatMap(\.self), into: &graph, label: "Effects.LiquidParticles")
                }
            })
        let contour = try graph.effectTexture(like: destination, format: .r16Float, label: "Liquid.Outline")
        let outline = EffectLibrary.pass(
            "liquid_particles_outline", textures: [contour, grid.density], buffers: [.value(SIMD3(cell, onset.unit * restDensity, Float(frame.context.pixelLength)))])
        try EffectLibrary.encode(gathered(particles, before: Float((1 - share) * last.seconds)) + [outline], into: &graph, label: "Effects.LiquidParticles")
        try body.with { body in body.outline = body.outline.drawn(by: .texture(contour)) }.encode(textures, in: frame.inClip, into: &graph)
    }
}
