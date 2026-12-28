public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OceanSurface: ComputeEffect {
    @Init(label: "_") public var sea: simulation_ocean_sea = .breeze
    public var look: effect_water_look = .sea
    public var foam: simulation_foam? = .whitecaps
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var lamps: [metal_light] = []
    public var sunlight: (any MTLTexture)? = nil
    public var level: Float = 0
    public var resolution: Int = 128
    public var foamResolution: Int = 512
    public var steps: Int = 24
    public var samples: Int = 8
    public var clock: SimulationClock = SimulationClock()

    public var drivers: EffectDriver { .clock }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: linear, of: frame, into: &graph).picture }
        let bands = withUnsafePointer(to: sea) { sea in unsafe simulation_ocean_bands(sea, UInt32(clamping: resolution)) }
        let target = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Ocean")
        let views = try scene.views(of: target)
        let cover = try foam.flatMap { foam throws(RenderingError) in try spread(foam, over: bands, to: frame.context.time, session: textures.session, into: &graph) }
        let fields: [effect_water_role: (any MTLTexture)?] = [
            .scene: light, .depth: scene.depth, .whole: try textures.leveled(scene.whole?.light, into: &graph), .whole_depth: scene.whole?.depth,
            .waves: try raised(over: bands, at: frame.context.time, into: &graph), .foam: cover, .sunlight: sunlight, .surroundings: scene.surroundings?.radiance
        ]
        let (window, surroundings) = (foam?.window ?? effect_water_window(), scene.environment)
        let plan = Pass.Plan(
            size: SIMD2(target.width, target.height), reading: fields.mapValues { image in image.map { image in .texture(image) } }, writing: [.picture: .texture(target)],
            library: .bundle(EffectLibrary.bundle)
        ) { [look, lamps, level, steps, samples] request, storage, bytes, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                let scene = unsafe effect_water_scene(
                    look: look, bands: bands, window: window, view: views.seen, whole: views.whole, surroundings: surroundings, lamps: lamps.baseAddress, lamp_count: UInt32(clamping: lamps.count),
                    level: level, steps: UInt32(clamping: steps), samples: UInt32(clamping: samples), encoding: linear)
                return withUnsafePointer(to: scene) { scene in unsafe effect_water_plan(scene, request, storage, bytes, refusal) }
            }
        }
        _ = try graph.encode(plan)
        try textures.present(target, as: metal_pixel_encoding(encoding: linear, alpha: .premultiplied), in: frame, into: &graph)
    }

    // --- [WAVES]

    private func raised(over bands: effect_water_bands, at time: Double, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let frame = simulation_ocean_frame(sea: sea, bands: bands, side: UInt32(clamping: resolution), time: time)
        let plan = Pass.Plan(simulation_ocean_plan, frame, size: SIMD2(resolution, resolution), making: [simulation_ocean_role.waves], library: .bundle(EffectLibrary.bundle))
        switch try graph.encode(plan)[simulation_ocean_role.waves]?.texture {
        case let waves?: return waves
        case nil: throw .unmet(.requiredInput)
        }
    }

    // --- [FOAM]

    private func spread(
        _ foam: simulation_foam, over bands: effect_water_bands, to time: Double, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (any MTLTexture)? {
        func plan(of step: SimulationStep, on stream: Pass.Plan.Stream, under waves: (any MTLTexture)? = nil) -> Pass.Plan {
            let frame = simulation_foam_frame(foam: foam, before: foam.window, bands: bands, interval: Float(step.seconds), side: UInt32(clamping: foamResolution))
            return Pass.Plan(
                simulation_foam_plan, frame, size: SIMD2(foamResolution, foamResolution), reading: [simulation_foam_role.waves: waves.map { waves in .texture(waves) }], stream: stream, step: step.index,
                library: .bundle(EffectLibrary.bundle))
        }
        let (stream, last, share) = try session.evolve(
            Self.self, for: [foam.window.center.x, foam.window.center.y, foam.window.size], over: [foamResolution, foamResolution, Int(foam.window.rings)], clock: clock, to: time, into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = Pass.Plan.Stream()
                try stream.allocate(plan(of: .first, on: stream), on: allocator.device, reusing: allocator.earlier)
                allocator.track(stream.allocations)
                return stream
            }, step: { stream, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: stream, under: raised(over: bands, at: step.time, into: &graph))) })
        let (before, after) = stream.states(of: simulation_foam_role.cover, at: last.index)
        return (share > 0 ? after : before)?.texture
    }
}
