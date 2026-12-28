public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LiquidParticles: ComputeEffect, Simulated {
    private struct Grid: Sendable {
        let masses: any MTLBuffer
        let density: any MTLTexture
    }

    public var count: Int
    @Init(label: "in") public var region: CGRect
    public var liquid: effect_poured = .water
    public var span: EffectLength = .share(1)
    public var container: Field? = nil
    public var cellSize: EffectLength = .share(8.0 / 1080)
    public var seed: UInt32 = 0
    public var body: LayerBody = LayerBody(
        outline: .picture, surface: LayerSurface(profile: LayerProfile(rise: 12, width: 12), material: .glass(dielectric_water, dispersion: 0), backing: LayerBacking(thickness: 12)))
    public var substeps: Int = 2
    public var clock: SimulationClock = .init()
    public var id: Int = 0

    public var drivers: EffectDriver { body.drivers.union([.clock, container?.drivers ?? []]) }
    public var authoredColors: [EffectColor] { body.authoredColors }
    public var withoutTransparency: Self { with { liquid in liquid.body = body.withoutTransparency } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { liquid.refusals + body.refusals(in: frame) }

    // --- [DRAWING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let destination = textures.destination
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let (side, pixel) = (extent.min(), Float(frame.context.pixelLength))
        let limit = min(Int(Int32.max) / Int(effect_poured_mass), destination.device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride)
        try RenderingError.require((1...limit).contains(count), .capacity(count, limit: limit))
        try RenderingError.require(region.width > 0 && region.height > 0 && (1...64).contains(substeps), .parameters)
        let cell = min(max(Float(frame.points(cellSize)) / pixel, 1), extent.max())
        let cells = SIMD2<UInt32>((extent / cell).rounded(.up))
        let entries = Int(cells.x) * Int(cells.y) * SIMD3<Int32>.scalarCount
        try RenderingError.require(entries <= Int(UInt32.max), .capacity(entries, limit: Int(UInt32.max)))
        let (sides, length) = (extent / side, Float(frame.points(span)) / (pixel * side))
        let spawn = SIMD4(Float(region.minX) * sides.x, Float(region.minY) * sides.y, Float(region.width) * sides.x, Float(region.height) * sides.y)
        var stated = effect_poured_step(liquid: liquid.held, spawn: spawn, cells: (cells.x, cells.y), cell: cell / side, interval: 0, pixel: pixel, seed: seed)
        (stated.liquid.gravity, stated.liquid.pressure, stated.liquid.fastest) = (stated.liquid.gravity * length, stated.liquid.pressure * length * length, stated.liquid.fastest * length)
        func at(_ seconds: Float) -> Pass.Argument {
            var step = stated
            step.interval = seconds
            return .value(step)
        }
        let session = textures.session.shared.instance(id)
        let grid = try session.resources(of: Grid.self, for: (cells.x, cells.y), in: graph) { allocator throws(RenderingError) in
            Grid(
                masses: try allocator.buffer(of: Int32.self, count: entries, label: "Liquid.Masses"),
                density: try allocator.texture(width: Int(cells.x), height: Int(cells.y), pixelFormat: .rgba32Float, label: "Liquid.Grid"))
        }
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let walls = (container ?? .value(-1)).combined(.product, with: .value(1 / (side * pixel)))
        func gathered(_ particles: any MTLBuffer, before seconds: Float = 0) -> [Pass] {
            [
                Pass.fill(grid.masses, range: 0..<grid.masses.length, value: 0),
                EffectLibrary.pass("effect_poured_scatter", buffers: [.buffer(particles), .buffer(grid.masses), at(seconds)], grid: points),
                EffectLibrary.pass("effect_poured_density", textures: [grid.density], buffers: [.buffer(grid.masses), at(0)])
            ]
        }
        let (particles, last, share) = try session.evolve(
            Self.self, for: (count, seed, spawn), clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Liquid.Particles") },
            step: { particles, step, graph throws(RenderingError) in
                switch step.index {
                case 0: try EffectLibrary.encode([EffectLibrary.pass("effect_poured_seed", buffers: [.buffer(particles), at(0)], grid: points)], into: &graph, label: "Effects.LiquidParticles")
                default:
                    let clearance = try graph.picture(of: walls, over: textures, format: .r16Float, in: frame.at(step.time))
                    let seconds = min(Float(step.seconds) / Float(substeps), stated.cell / stated.liquid.fastest)
                    let moved = EffectLibrary.pass("effect_poured_move", textures: [grid.density, clearance], buffers: [.buffer(particles), at(seconds)], grid: points)
                    try EffectLibrary.encode(Array(repeating: gathered(particles) + [moved], count: substeps).flatMap(\.self), into: &graph, label: "Effects.LiquidParticles")
                }
            })
        let contour = try graph.effectTexture(like: destination, format: .r16Float, label: "Liquid.Outline")
        let outline = EffectLibrary.pass("effect_poured_outline", textures: [contour, grid.density], buffers: [at(0)])
        try EffectLibrary.encode(gathered(particles, before: Float((1 - share) * last.seconds)) + [outline], into: &graph, label: "Effects.LiquidParticles")
        try body.with { body in body.outline = body.outline.drawn(by: .texture(contour)) }.encode(textures, in: frame.inClip, into: &graph)
    }
}
