public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LiquidParticles: ComputeEffect, Simulated {
    public var count: Int
    @Init(label: "in") public var region: CGRect
    public var liquid: effect_poured = .water
    public var span: EffectLength = .share(1)
    public var container: Field? = nil
    public var cellSize: EffectLength = .share(8.0 / 1080)
    public var seed: UInt32 = 0
    public var body: LayerBody = LayerBody(
        outline: .picture, surface: LayerSurface(profile: LayerProfile(rise: 12, width: 12), material: .glass(shading_dielectric.water, dispersion: 0), backing: LayerBacking(thickness: 12)))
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
        let size = SIMD2(destination.width, destination.height)
        let (sides, length, cell) = (extent / side, Float(frame.points(span)), Float(frame.points(cellSize)))
        let spawn = SIMD4(Float(region.minX) * sides.x, Float(region.minY) * sides.y, Float(region.width) * sides.x, Float(region.height) * sides.y)
        let scene = effect_poured_scene(
            liquid: liquid.held, spawn: spawn, span: length, cell: cell, pixel: pixel, interval: 0, before: 0, seed: seed, count: UInt32(exactly: count) ?? 0, substeps: UInt32(clamping: substeps))
        func plan(_ step: SimulationStep, on stream: Pass.Plan.Stream, within walls: (any MTLTexture)? = nil) -> Pass.Plan {
            var moving = scene
            moving.interval = Float(step.seconds)
            let reading: [effect_poured_role: Pass.Plan.Resource?] = [.container: walls.map { walls in .texture(walls) }]
            return Pass.Plan(
                unsafe effect_poured_plan, moving, size: size, reading: reading, making: [.particles], stream: stream, step: step.index, library: .bundle(EffectLibrary.bundle))
        }
        let session = try textures.session.solver(Self.self, as: id, of: (count, liquid.version, spawn, length, cell, pixel, container, seed, substeps, clock), in: graph)
        let poured = try session.evolve(
            Self.self, for: (count, seed, spawn), clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.stream { stream in plan(.first, on: stream) } },
            step: { stream, step, graph throws(RenderingError) in
                let walls = try (step.index == 0 ? nil : container).map { field throws(RenderingError) in
                    let clearance = field.combined(.product, with: .value(1 / (side * pixel)))
                    return try graph.picture(of: clearance, over: textures, format: .r16Float, in: frame.at(step.time))
                }
                return [.plan(plan(step, on: stream, within: walls))]
            })
        let particles = poured.state.states(of: effect_poured_role.particles, at: poured.last.index).current
        let contour = try graph.effectTexture(like: destination, format: .r16Float, label: "Liquid.Outline")
        var drawn = scene
        drawn.before = Float((1 - poured.share) * poured.last.seconds)
        try graph.encode(
            Pass.Plan(unsafe effect_poured_plan, drawn, reading: [effect_poured_role.particles: particles], writing: [.outline: .texture(contour)], library: .bundle(EffectLibrary.bundle)))
        try body.with { body in body.outline = body.outline.drawn(by: .texture(contour)) }.encode(textures, in: frame.inClip, into: &graph)
    }
}
