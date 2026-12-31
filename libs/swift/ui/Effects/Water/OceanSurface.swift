internal import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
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
    public var gathering: effect_water_gathering = .net
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var lamps: [SceneLamp] = []
    public var sunlight: FieldPicture? = nil
    public var level: Float = 0
    public var resolution: Int = 128
    public var foamResolution: Int = 512
    public var steps: Int = 24
    public var samples: Int = 8
    public var clock: SimulationClock = SimulationClock(mostSteps: 32)

    public var drivers: EffectDriver {
        let (rippled, lit) = (ripples?.heights.drivers ?? [], sunlight?.drivers ?? [])
        return [.clock, rippled, lit, scene.drivers, lamps.pictures.drivers]
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let counts = unsafe effect_water_scene.refusals(of: Double(steps), at: \.steps) + effect_water_scene.refusals(of: Double(samples), at: \.samples)
        return sea.refusals + look.refusals + gathering.refusals + (foam?.refusals ?? []) + lamps.refusals + counts
    }

    private func bands() throws(RenderingError) -> effect_water_bands {
        try RenderingError.require(none: sea.refusals + simulation_ocean_frame.refusals(of: Double(resolution), at: \.side))
        return withUnsafePointer(to: sea) { sea in unsafe simulation_ocean_bands(sea, UInt32(resolution)) }
    }

    private func admitted(_ foam: simulation_foam) throws(RenderingError) -> simulation_foam {
        try RenderingError.require(none: foam.refusals + simulation_foam_frame.refusals(of: Double(foamResolution), at: \.side))
        return foam
    }

    private func window(of foam: simulation_foam, over bands: effect_water_bands, at time: Double) -> effect_water_window {
        withUnsafePointer(to: foam) { foam in withUnsafePointer(to: bands) { bands in unsafe simulation_foam_window(foam, bands, UInt32(foamResolution), time) } }
    }

    private func plan(
        size: SIMD2<Int>, seen views: (seen: shading_camera_view, whole: shading_camera_view), over bands: effect_water_bands, foaming window: effect_water_window?, lit lamps: [BoundLamp],
        reading: [effect_water_role: Pass.Plan.Resource?], writing: [effect_water_role: Pass.Plan.Resource] = [:]
    ) -> Pass.Plan {
        let region = ripples.map { ripples in effect_water_ripples(corner: .init(x: ripples.corner.x, y: ripples.corner.y), size: .init(x: ripples.size.x, y: ripples.size.y), highest: ripples.highest)
        }
        let surroundings = scene.environment
        return Pass.Plan(size: size, reading: reading, writing: writing, library: EffectLibrary.planLibrary, reaching: lamps.flatMap(\.reaching)) {
            [look, gathering, level, steps, samples] request, storage, bytes, refusal in
            lamps.map(\.record).withUnsafeBufferPointer { lamps in
                let scene = unsafe effect_water_scene(
                    look: look, bands: bands, window: window ?? effect_water_window(), ripples: region ?? effect_water_ripples(), gathering: gathering, view: views.seen, whole: views.whole,
                    surroundings: surroundings, lamps: lamps.baseAddress, lamp_count: UInt32(lamps.count), level: level, steps: UInt32(clamping: steps), samples: UInt32(clamping: samples),
                    encoding: shading_color_encoding())
                return withUnsafePointer(to: scene) { scene in unsafe effect_water_plan(scene, request, storage, bytes, refusal) }
            }
        }
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let read = scene.reads(in: frame)
        let (surveyed, bands) = (try lamps.surveyed(within: Int(effect_water_most_lamps)), try bands())
        let given: [effect_water_role: Bool] = [
            .scene: true, .depth: read.depth, .whole: read.whole, .whole_depth: read.wholeDepth, .waves: true, .foam: foam != nil, .ripples: ripples != nil, .sunlight: sunlight != nil,
            .surroundings: read.surroundings
        ]
        let isBounded = !scene.readsContent && sunlight?.source != .content && ripples?.heights.readsContent != true && !lamps.readsContent
        let window = try foam.map { foam throws(RenderingError) in window(of: try admitted(foam), over: bands, at: frame.context.time) }
        return try isBounded ? plan(size: frame.pixels, seen: scene.views(of: frame.pixels, in: frame), over: bands, foaming: window, lit: surveyed, reading: .expected(where: given)).reach : .whole
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Ocean", into: &graph) { light, target, graph throws(RenderingError) in
            let size = SIMD2(target.width, target.height)
            let seen = try scene.pictures(beside: light, over: textures, in: frame, into: &graph)
            let lit = try graph.lit(lamps, within: Int(effect_water_most_lamps), over: textures, in: frame)
            let bands = try bands()
            var moments: [Double: (waves: any MTLTexture, motion: any MTLTexture)] = [:]
            func raised(at time: Double, _ graph: inout PassGraph) throws(RenderingError) -> (waves: any MTLTexture, motion: any MTLTexture) {
                let made =
                    switch moments[time] {
                    case let known?: known
                    case nil: try waves(at: time, into: &graph)
                    }
                moments[time] = made
                return made
            }
            let shown = try raised(at: frame.context.time, &graph)
            let foam = try foam.map { foam throws(RenderingError) in try spread(admitted(foam), over: bands, to: frame.context.time, session: textures.session, into: &graph, raising: raised) }
            let fields: [effect_water_role: Pass.Plan.Resource?] = .pictures([
                .scene: light, .depth: seen.depth, .whole: seen.whole, .whole_depth: seen.wholeDepth, .waves: shown.waves, .foam: foam?.age,
                .sunlight: try graph.texture(laying: sunlight?.holding(.data), over: textures, in: frame), .surroundings: seen.surroundings
            ])
            let laid = try laid(of: textures, in: frame, into: &graph)
            let given = fields.merging(laid) { _, laid in laid }
            try graph.encode(plan(size: size, seen: scene.views(of: size, in: frame), over: bands, foaming: foam?.window, lit: lit, reading: given, writing: [.picture: .texture(target)]))
        }
    }

    // --- [WAVES]

    private func waves(at time: Double, into graph: inout PassGraph) throws(RenderingError) -> (waves: any MTLTexture, motion: any MTLTexture) {
        let given = try graph.encode(waved(at: time))
        return (
            waves: try RenderingError.require(given[simulation_ocean_role.waves]?.texture, or: .unmet(.requiredInput)),
            motion: try RenderingError.require(given[simulation_ocean_role.motion]?.texture, or: .unmet(.requiredInput))
        )
    }

    private func waved(at time: Double) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(none: simulation_ocean_frame.refusals(of: Double(resolution), at: \.side))
        let frame = simulation_ocean_frame(sea: sea, side: UInt32(resolution), time: time)
        return Pass.Plan(unsafe simulation_ocean_plan, frame, size: SIMD2(resolution, resolution), making: [simulation_ocean_role.waves, .motion], library: .bundle(EffectLibrary.bundle))
    }

    private func laid(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> [effect_water_role: Pass.Plan.Resource?] {
        try ripples.map { ripples throws(RenderingError) in
            let size = SIMD2(abs(ripples.size.x), abs(ripples.size.y))
            try RenderingError.require(
                size.min() > 0 && size.max() < .infinity, .unfit, at: "ripples.size", stating: "Ripples lie over a finite part of the water, and a length below 0 turns them around")
            let region = EffectFrame(size: CGSize(size), context: frame.context, budget: frame.budget)
            let grid = try SimulationSpace(metersAcross: size.min(), cells: ripples.cells).grid(in: region)
            let content = try textures.content(for: [ripples.heights], in: frame, into: &graph)
            return try grid.volumes([(effect_water_role.ripples, ripples.heights, .r16Float)], showing: content, of: textures, in: region, into: &graph)
        } ?? [:]
    }

    // --- [FOAM]

    private func spread(
        _ foam: simulation_foam, over bands: effect_water_bands, to time: Double, session: ComputeEffectSession, into graph: inout PassGraph,
        raising raised: (Double, inout PassGraph) throws(RenderingError) -> (waves: any MTLTexture, motion: any MTLTexture)
    ) throws(RenderingError) -> (age: any MTLTexture, window: effect_water_window) {
        let side = UInt32(foamResolution)
        func covered(at time: Double) -> effect_water_window { window(of: foam, over: bands, at: time) }
        func plan(of step: SimulationStep, after before: effect_water_window, on stream: Pass.Plan.Stream, under water: (waves: any MTLTexture, motion: any MTLTexture)? = nil) -> Pass.Plan {
            let frame = simulation_foam_frame(foam: foam, before: before, bands: bands, side: side, interval: Float(step.seconds), time: step.time, domain: .init())
            return Pass.Plan(
                unsafe simulation_foam_plan, frame, size: SIMD2(foamResolution, foamResolution),
                reading: [simulation_foam_role.waves: water.map { .texture($0.waves) }, .motion: water.map { .texture($0.motion) }], stream: stream, step: step.index,
                library: .bundle(EffectLibrary.bundle))
        }
        var clock = clock
        let past = try plan(of: clock.step(reaching: 1 / clock.stepsPerSecond), after: covered(at: 0), on: Pass.Plan.Stream()).past
        clock.mostLag = max(clock.mostLag, Double(past.pictures ?? 0) / clock.stepsPerSecond)
        let run = try session.evolve(
            Self.self, for: .init(ComputeEffectSession.RecordKey(sea), resolution, ComputeEffectSession.RecordKey(foam), self.clock),
            over: [foamResolution, foamResolution, Int(covered(at: time).rings)], clock: clock, to: time, into: &graph,
            make: { allocator throws(RenderingError) in
                (stream: try allocator.stream { stream in plan(of: .first, after: covered(at: 0), on: stream) }, windows: SubmittedValue<[Int: effect_water_window]>([:]))
            },
            step: { state, step, graph throws(RenderingError) in
                let before = state.windows.value(in: graph)[step.index - 1] ?? covered(at: step.time - step.seconds)
                state.windows.keep(covered(at: step.time), at: step.index, in: &graph)
                return [.plan(plan(of: step, after: before, on: state.stream, under: try raised(step.time, &graph)))]
            })
        let last = run.last
        let ages = try run.state.stream.recorded(in: graph).textures(of: simulation_foam_role.age, at: last)
        let (age, index, moment) = run.share > 0 ? (ages.after, last.index, last.time) : (ages.before, last.index - 1, last.time - last.seconds)
        return (age, run.state.windows.value(in: graph)[index] ?? covered(at: moment))
    }
}
