internal import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SimulationLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OceanSurface: ComputeEffect {
    @MemberwiseInit(.public) public struct Ripples: Hashable, Sendable {
        @Init(label: "_") public var heights: Field
        public var corner: SIMD2<Float>
        public var size: SIMD2<Float>
        public var highest: Float = 0.1
        public var cells: Int = 256
    }

    private final class Foam: Sendable {
        let stream = Pass.Plan.Stream()
        private let windows = Mutex<[Int: effect_water_window]>([:])

        func keep(_ window: effect_water_window, at index: Int) { windows.withLock { windows in windows = [index - 1: windows[index - 1], index: window].compactMapValues(\.self) } }

        func window(at index: Int) -> effect_water_window? { windows.withLock { windows in windows[index] } }
    }

    @Init(label: "_") public var sea: simulation_ocean_sea = .breeze
    public var look: effect_water_look = .sea
    public var foam: simulation_foam? = .whitecaps
    public var ripples: Ripples? = nil
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var lamps: [metal_light] = []
    public var sunlight: (any MTLTexture)? = nil
    public var level: Float = 0
    public var resolution: Int = 128
    public var foamResolution: Int = 512
    public var steps: Int = 24
    public var samples: Int = 8
    public var clock: SimulationClock = SimulationClock(mostSteps: 32)

    public var drivers: EffectDriver { (ripples?.heights.drivers ?? []).union(.clock) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: linear, of: frame, into: &graph).picture }
        let bands = withUnsafePointer(to: sea) { sea in unsafe simulation_ocean_bands(sea, UInt32(clamping: resolution)) }
        let target = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Ocean")
        let views = try scene.views(of: target)
        let foam = try foam.map { foam throws(RenderingError) in try spread(foam, over: bands, to: frame.context.time, session: textures.session, into: &graph) }
        let fields: [effect_water_role: (any MTLTexture)?] = [
            .scene: light, .depth: scene.depth, .whole: try textures.leveled(scene.whole?.light, into: &graph), .whole_depth: scene.whole?.depth,
            .waves: try raised(over: bands, at: frame.context.time, into: &graph), .foam: foam?.age, .sunlight: sunlight, .surroundings: scene.surroundings?.radiance
        ]
        let given = try fields.mapValues { image in image.map { image in Pass.Plan.Resource.texture(image) } }.merging(laid(of: textures, in: frame, into: &graph)) { _, laid in laid }
        let region = ripples.map { ripples in effect_water_ripples(corner: .init(x: ripples.corner.x, y: ripples.corner.y), size: .init(x: ripples.size.x, y: ripples.size.y), highest: ripples.highest) }
        let surroundings = scene.environment
        let plan = Pass.Plan(size: SIMD2(target.width, target.height), reading: given, writing: [.picture: .texture(target)], library: .bundle(EffectLibrary.bundle)) {
            [look, lamps, level, steps, samples] request, storage, bytes, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                let scene = unsafe effect_water_scene(
                    look: look, bands: bands, window: foam?.window ?? effect_water_window(), ripples: region ?? effect_water_ripples(), view: views.seen, whole: views.whole, surroundings: surroundings,
                    lamps: lamps.baseAddress, lamp_count: UInt32(clamping: lamps.count), level: level, steps: UInt32(clamping: steps), samples: UInt32(clamping: samples), encoding: linear)
                return withUnsafePointer(to: scene) { scene in unsafe effect_water_plan(scene, request, storage, bytes, refusal) }
            }
        }
        _ = try graph.encode(plan)
        try textures.present(target, as: metal_pixel_encoding(encoding: linear, alpha: .premultiplied), in: frame, into: &graph)
    }

    // --- [WAVES]

    private func raised(over bands: effect_water_bands, at time: Double, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let frame = simulation_ocean_frame(sea: sea, bands: bands, side: UInt32(clamping: resolution), time: time)
        let plan = unsafe Pass.Plan(simulation_ocean_plan, frame, size: SIMD2(resolution, resolution), making: [simulation_ocean_role.waves], library: .bundle(EffectLibrary.bundle))
        switch try graph.encode(plan)[simulation_ocean_role.waves]?.texture {
        case let waves?: return waves
        case nil: throw .unmet(.requiredInput)
        }
    }

    private func laid(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> [effect_water_role: Pass.Plan.Resource?] {
        switch ripples {
        case nil: return [:]
        case let ripples?:
            let region = EffectFrame(size: CGSize(width: Double(ripples.size.x), height: Double(ripples.size.y)), context: frame.context, budget: frame.budget)
            let grid = try SimulationSpace(metersAcross: ripples.size.min(), cells: ripples.cells).grid(in: region)
            let now = SimulationStep(index: 0, time: frame.context.time, seconds: 0)
            return try grid.volumes([(effect_water_role.ripples, ripples.heights, .r16Float)], at: now, showing: nil, of: textures, in: region, into: &graph)
        }
    }

    // --- [FOAM]

    private func spread(
        _ foam: simulation_foam, over bands: effect_water_bands, to time: Double, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (age: (any MTLTexture)?, window: effect_water_window) {
        let side = UInt32(clamping: foamResolution)
        func window(at time: Double) -> effect_water_window {
            withUnsafePointer(to: foam) { foam in withUnsafePointer(to: bands) { bands in unsafe simulation_foam_window(foam, bands, side, time) } }
        }
        func plan(of step: SimulationStep, on state: Foam, under waves: (any MTLTexture)? = nil) -> Pass.Plan {
            let before = state.window(at: step.index - 1) ?? window(at: step.time - step.seconds)
            let frame = simulation_foam_frame(foam: foam, before: before, bands: bands, side: side, time: step.time, interval: Float(step.seconds))
            return unsafe Pass.Plan(
                simulation_foam_plan, frame, size: SIMD2(foamResolution, foamResolution), reading: [simulation_foam_role.waves: waves.map { waves in .texture(waves) }], stream: state.stream,
                step: step.index, library: .bundle(EffectLibrary.bundle))
        }
        var clock = clock
        clock.mostLag = max(clock.mostLag, Double(effect_water_foam_gone + 1) / Double(effect_water_foam_half_life) * Double(foam.half_life))
        let (state, last, share) = try session.evolve(
            Self.self, for: bands.tile, over: [foamResolution, foamResolution, Int(window(at: time).rings)], clock: clock, to: time, into: &graph,
            make: { allocator throws(RenderingError) in
                let state = Foam()
                try state.stream.allocate(plan(of: .first, on: state), on: allocator.device, reusing: allocator.earlier)
                allocator.track(state.stream.allocations)
                return state
            },
            step: { state, step, graph throws(RenderingError) in
                _ = try graph.encode(plan(of: step, on: state, under: raised(over: bands, at: step.time, into: &graph)))
                state.keep(window(at: step.time), at: step.index)
            })
        let ages = state.stream.states(of: simulation_foam_role.age, at: last.index)
        let shown = share > 0 ? (age: ages.current, index: last.index, time: last.time) : (age: ages.before, index: last.index - 1, time: last.time - last.seconds)
        return (shown.age?.texture, state.window(at: shown.index) ?? window(at: shown.time))
    }
}
