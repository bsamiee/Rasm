public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PaneDrops: ComputeEffect {
    @MemberwiseInit(.public) public struct Stroke: Sendable {
        @Init(label: "_") public var path: effect_drops_stroke
        public var during: Range<Double>

        fileprivate func part(of step: SimulationStep) -> effect_drops_stroke? {
            let span = (step.time - step.seconds)..<step.time
            let shared = during.clamped(to: span)
            func place(at time: Double) -> SIMD2<Float> { path.from + (path.to - path.from) * Float((time - during.lowerBound) / (during.upperBound - during.lowerBound)) }
            var part = path
            (part.from, part.to) = (place(at: shared.lowerBound), place(at: shared.upperBound))
            return during.overlaps(span) ? part : nil
        }
    }

    @MemberwiseInit(.public) public struct Whole: Sendable {
        public var light: any MTLTexture
        public var metersOfPane: SIMD4<Float>
    }

    @Init(label: "_") public var drops: effect_drops = .rain
    @Init(label: "in") public var storm: Storm
    public var strokes: [Stroke] = []
    public var whole: Whole? = nil
    public var clock: SimulationClock = SimulationClock()

    public var drivers: EffectDriver { .clock }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (light, encoding) = try textures.working(in: shading_color_encoding(), of: frame, into: &graph)
        let (forms, last, share) = try textures.session.evolve(
            Self.self, for: drops.capacity, over: [light.width, light.height], clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try StreamedPictures(like: light, by: allocator) { step, forms in plan(of: step, on: forms) } },
            step: { forms, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: forms)) })
        let target = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.PaneDrops")
        let given: [effect_drops_role: (any MTLTexture)?] = [.scene: light, .whole: whole?.light, .form: forms.picture(at: last, share: share)]
        let picture = plan(
            of: last, size: SIMD2(light.width, light.height), reading: given.mapValues { image in image.map { image in .texture(image) } }, writing: [.picture: .texture(target)])
        _ = try graph.encode(picture)
        try textures.present(target, as: encoding, in: frame, into: &graph)
    }

    private func plan(of step: SimulationStep, on forms: StreamedPictures) -> Pass.Plan {
        let form = step.states(in: forms.shown).after
        return plan(of: step, size: SIMD2(form.width, form.height), writing: [.form: .texture(form)], stream: forms.stream)
    }

    private func plan(
        of step: SimulationStep, size: SIMD2<Int>, reading: [effect_drops_role: Pass.Plan.Resource?] = [:], writing: [effect_drops_role: Pass.Plan.Resource], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let (weather, moved) = (storm.record(), strokes.compactMap { stroke in stroke.part(of: step) })
        let kept: Set<effect_drops_role> = stream == nil ? [] : [.drops, .film]
        return Pass.Plan(
            size: size, reading: reading, writing: writing, making: kept, stream: stream, step: stream.map { _ in step.index }, library: .bundle(EffectLibrary.bundle)
        ) { [drops, whole] request, storage, bytes, refusal in
            moved.withUnsafeBufferPointer { strokes in
                var scene = unsafe effect_drops_scene()
                unsafe (scene.storm, scene.drops, scene.time, scene.elapsed) = (weather, drops, step.time, Float(step.seconds))
                unsafe (scene.strokes, scene.stroke_count, scene.part) = (strokes.baseAddress, UInt32(clamping: strokes.count), whole?.metersOfPane ?? .zero)
                return withUnsafePointer(to: scene) { scene in unsafe effect_drops_plan(scene, request, storage, bytes, refusal) }
            }
        }
    }
}
