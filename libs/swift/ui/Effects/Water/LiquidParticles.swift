internal import Containers
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LiquidParticles: ComputeEffect, Simulated {
    public var count: Int
    @Init(label: "in") public var region: CGRect
    public var liquid: simulation_liquid_matter = .water
    public var span: EffectLength = .share(1)
    public var container: Field? = nil
    public var cellSize: EffectLength = .share(8.0 / 1080)
    public var seed: UInt32 = 0
    public var body: LayerBody = LayerBody(
        outline: .picture, surface: LayerSurface(profile: LayerProfile(rise: 12, width: 12), material: .glass(shading_dielectric.water, dispersion: 0), backing: LayerBacking(thickness: 12)))
    public var substeps: Int = 2
    public var cycles: Int = 2
    public var clock: SimulationClock = .init()
    public var id: Int = 0

    public var drivers: EffectDriver { body.drivers.union([.clock, container?.drivers ?? []]) }
    public var authoredColors: [EffectColor] { body.authoredColors }
    public var withoutTransparency: Self { with { liquid in liquid.body = body.withoutTransparency } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { liquid.refusals + body.refusals(in: frame) }

    // --- [DRAWING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let destination = textures.destination
        let (size, bounds) = (SIMD2(destination.width, destination.height), frame.bounds.size.extent)
        let (length, cell) = (Float(frame.points(span)), max(Float(frame.pixelSize.width), Float(frame.points(cellSize))))
        try RenderingError.require(length > 0 && length < .infinity && cell < .infinity, .parameters)
        let numbers: [[RenderingError.Refusal]] = [
            simulation_liquid_frame.refusals(of: Double(count), at: \.count), simulation_liquid_frame.refusals(of: Double(substeps), at: \.substeps),
            simulation_liquid_frame.refusals(of: Double(cycles), at: \.cycles)
        ]
        try RenderingError.require(none: Array(numbers.joined()))
        let side = bounds.min()
        let cells = try RenderingError.require(Int(exactly: max(1, (side / cell).rounded())), or: .unmet(.parameters))
        let space = SimulationSpace(metersAcross: side / length, cells: cells)
        let grid = try space.grid(in: frame)
        let counts = grid.domain.cells(near: cell / length)
        let corner = SIMD2<Float>(Float(region.minX), Float(region.minY))
        let sides = SIMD2<Float>(grid.size.x, grid.size.y)
        let spawn = SIMD4<Float>(lowHalf: corner * sides, highHalf: region.size.extent * sides)
        let scene = simulation_liquid_frame(
            domain: grid.domain, cells: grid.with(cells: counts).counts, matter: liquid.held, start: .init(x: spawn.x, y: spawn.y, z: 0), span: .init(x: spawn.z, y: spawn.w, z: grid.size.z),
            interval: 0, time: 0, before: 0, scale: length, seed: seed, count: UInt32(count), substeps: UInt32(substeps), cycles: UInt32(cycles))
        func plan(_ step: SimulationStep, on stream: Pass.Plan.Stream, within walls: (any MTLTexture)? = nil) -> Pass.Plan {
            let reading: [simulation_liquid_role: Pass.Plan.Resource?] = [.container: walls.map { walls in Pass.Plan.Resource.texture(walls) }]
            return Pass.Plan(size: size, reading: reading, making: [.particles, .affine], stream: stream, step: step.index, library: EffectLibrary.planLibrary) {
                request, storage, bytes, refusal in
                var moving = unsafe simulation_liquid_step(frame: scene, sources: .init(), follows: .init())
                unsafe moving.frame.interval = Float(step.seconds)
                unsafe moving.frame.time = Float(step.time)
                return unsafe simulation_liquid_plan(&moving, request, storage, bytes, refusal)
            }
        }
        let session = try textures.session.solver(Self.self, as: id, of: .init(count, ComputeEffectSession.RecordKey(liquid), spawn, length, cell, counts, container, seed, substeps, cycles, clock), in: &graph)
        let poured = try session.evolve(
            Self.self, for: .init(count, seed, spawn, counts, grid.size), clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.stream { stream in plan(.first, on: stream) } },
            step: { stream, step, graph throws(RenderingError) in
                let walls = try (step.index == 0 ? nil : container).map { field throws(RenderingError) in try graph.picture(of: field, over: textures, format: .r16Float, in: frame.at(step.time)) }
                return [.plan(plan(step, on: stream, within: walls))]
            })
        let stream = poured.state.recorded(in: graph)
        let particles = stream.states(of: simulation_liquid_role.particles, at: poured.last.index).current
        let slopes = stream.states(of: simulation_liquid_role.affine, at: poured.last.index).current
        let contour = try graph.effectTexture(like: destination, format: .r16Float, label: "Liquid.Outline")
        let before = Float((1 - poured.share) * poured.last.seconds)
        let outline = Pass.Plan(reading: [simulation_liquid_role.particles: particles, .affine: slopes], writing: [.outline: .texture(contour)], library: .bundle(EffectLibrary.bundle)) {
            request, storage, bytes, refusal in
            var drawn = unsafe simulation_liquid_step(frame: scene, sources: .init(), follows: .init())
            unsafe drawn.frame.before = before
            return unsafe simulation_liquid_plan(&drawn, request, storage, bytes, refusal)
        }
        try graph.encode(outline)
        try body.with { body in body.outline = body.outline.drawn(by: .texture(contour)) }.encode(textures, in: frame.inClip, into: &graph)
    }
}
