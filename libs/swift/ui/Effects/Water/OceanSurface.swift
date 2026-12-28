internal import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct OceanSurface: ComputeEffect, Simulated {
    @DefaultedCodable @MemberwiseInit(.public) public struct Ripples: Hashable, Sendable {
        @Init(label: "_") public var heights: Field
        public var corner: SIMD2<Float>
        public var size: SIMD2<Float>
        public var highest: Float = 0.1
        public var cells: Int = 256
    }

    @Init(label: "_") public var sea: simulation_ocean_sea = .breeze
    public var look: effect_water_look = .sea
    public var foam: simulation_foam? = .whitecaps
    public var ripples: Ripples? = nil
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var lamps: [metal_light] = []
    public var sunlight: FieldPicture? = nil
    public var level: Float = 0
    public var resolution: Int = 128
    public var foamResolution: Int = 512
    public var steps: Int = 24
    public var samples: Int = 8
    public var clock: SimulationClock = SimulationClock(mostSteps: 32)

    public var drivers: EffectDriver {
        let (rippled, lit) = (ripples?.heights.drivers ?? [], sunlight?.drivers ?? [])
        return [.clock, rippled, lit, scene.drivers]
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        try textures.lit(in: linear, of: frame, label: "Effects.Ocean", into: &graph) { light, target, graph throws(RenderingError) in
            let bands = withUnsafePointer(to: sea) { sea in unsafe simulation_ocean_bands(sea, UInt32(clamping: resolution)) }
            let views = try scene.views(of: target)
            let seen = try scene.pictures(over: textures, in: frame, into: &graph)
            let foam = try foam.map { foam throws(RenderingError) in try spread(foam, over: bands, to: frame.context.time, session: textures.session, into: &graph) }
            let fields: [effect_water_role: (any MTLTexture)?] = [
                .scene: light, .depth: seen.depth, .whole: seen.whole, .whole_depth: seen.wholeDepth, .waves: try raised(at: frame.context.time, into: &graph), .foam: foam?.age,
                .sunlight: try graph.texture(laying: sunlight?.holding(.data), over: textures, in: frame), .surroundings: seen.surroundings
            ]
            let laid = try laid(of: textures, in: frame, into: &graph)
            let given = fields.mapValues { image in image.map { image in Pass.Plan.Resource.texture(image) } }.merging(laid) { _, laid in laid }
            let region = ripples.map { ripples in
                effect_water_ripples(corner: .init(x: ripples.corner.x, y: ripples.corner.y), size: .init(x: ripples.size.x, y: ripples.size.y), highest: ripples.highest)
            }
            let surroundings = scene.environment
            let plan = Pass.Plan(size: SIMD2(target.width, target.height), reading: given, writing: [.picture: .texture(target)], library: .bundle(EffectLibrary.bundle)) {
                [look, lamps, level, steps, samples] request, storage, bytes, refusal in
                lamps.withUnsafeBufferPointer { lamps in
                    let scene = unsafe effect_water_scene(
                        look: look, bands: bands, window: foam?.window ?? effect_water_window(), ripples: region ?? effect_water_ripples(), view: views.seen, whole: views.whole,
                        surroundings: surroundings, lamps: lamps.baseAddress, lamp_count: UInt32(clamping: lamps.count), level: level, steps: UInt32(clamping: steps),
                        samples: UInt32(clamping: samples), encoding: linear)
                    return withUnsafePointer(to: scene) { scene in unsafe effect_water_plan(scene, request, storage, bytes, refusal) }
                }
            }
            try graph.encode(plan)
        }
    }

    // --- [WAVES]

    private func raised(at time: Double, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let frame = simulation_ocean_frame(sea: sea, side: UInt32(clamping: resolution), time: time)
        let plan = Pass.Plan(unsafe simulation_ocean_plan, frame, size: SIMD2(resolution, resolution), making: [simulation_ocean_role.waves], library: .bundle(EffectLibrary.bundle))
        switch try graph.encode(plan)[simulation_ocean_role.waves]?.texture {
        case let waves?: return waves
        case nil: throw .unmet(.requiredInput)
        }
    }

    private func laid(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> [effect_water_role: Pass.Plan.Resource?] {
        try ripples.map { ripples throws(RenderingError) in
            let region = EffectFrame(size: CGSize(width: Double(ripples.size.x), height: Double(ripples.size.y)), context: frame.context, budget: frame.budget)
            let grid = try SimulationSpace(metersAcross: ripples.size.min(), cells: ripples.cells).grid(in: region)
            return try grid.volumes([(effect_water_role.ripples, ripples.heights, .r16Float)], of: textures, in: region, into: &graph)
        } ?? [:]
    }

    // --- [FOAM]

    private func spread(
        _ foam: simulation_foam, over bands: effect_water_bands, to time: Double, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (age: any MTLTexture, window: effect_water_window) {
        let side = UInt32(clamping: foamResolution)
        func window(at time: Double) -> effect_water_window { withUnsafePointer(to: foam) { foam in withUnsafePointer(to: bands) { bands in unsafe simulation_foam_window(foam, bands, side, time) } } }
        func plan(of step: SimulationStep, after before: effect_water_window, on stream: Pass.Plan.Stream, under waves: (any MTLTexture)? = nil) -> Pass.Plan {
            let frame = simulation_foam_frame(foam: foam, before: before, bands: bands, side: side, interval: Float(step.seconds), time: step.time)
            return Pass.Plan(
                unsafe simulation_foam_plan, frame, size: SIMD2(foamResolution, foamResolution), reading: [simulation_foam_role.waves: waves.map { waves in .texture(waves) }], stream: stream,
                step: step.index, library: .bundle(EffectLibrary.bundle))
        }
        var clock = clock
        let past = try plan(of: clock.step(reaching: 1 / clock.stepsPerSecond), after: window(at: 0), on: Pass.Plan.Stream()).past
        clock.mostLag = max(clock.mostLag, Double(past.pictures ?? 0) / clock.stepsPerSecond)
        let run = try session.evolve(
            Self.self, for: bands.tile, over: [foamResolution, foamResolution, Int(window(at: time).rings)], clock: clock, to: time, into: &graph,
            make: { allocator throws(RenderingError) in
                (stream: try allocator.stream { stream in plan(of: .first, after: window(at: 0), on: stream) }, windows: [StepNote<effect_water_window>(), StepNote<effect_water_window>()])
            },
            step: { state, step, graph throws(RenderingError) in
                let notes = step.states(in: state.windows)
                let before = notes.before.value(at: step.index - 1) ?? window(at: step.time - step.seconds)
                notes.after.keep(window(at: step.time), at: step.index)
                return [.plan(plan(of: step, after: before, on: state.stream, under: try raised(at: step.time, into: &graph)))]
            })
        let (last, notes) = (run.last, run.last.states(in: run.state.windows))
        let ages = try run.state.stream.textures(of: simulation_foam_role.age, at: last)
        return run.share > 0 ? (ages.after, notes.after.value(at: last.index) ?? window(at: last.time)) : (ages.before, notes.before.value(at: last.index - 1) ?? window(at: last.time - last.seconds))
    }
}
