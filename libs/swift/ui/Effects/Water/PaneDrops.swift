public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PaneDrops: ComputeEffect, Simulated {
    @DefaultedCodable @MemberwiseInit(.public) public struct Stroke: Sendable {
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

    @DefaultedCodable @MemberwiseInit(.public) public struct Whole: Sendable {
        public var light: FieldPicture
        public var metersOfPane: SIMD4<Float>
    }

    @Init(label: "_") public var drops: effect_drops = .rain
    @Init(label: "in") public var storm: Storm
    public var strokes: [Stroke] = []
    public var whole: Whole? = nil
    public var clock: SimulationClock = SimulationClock()

    public var drivers: EffectDriver { (whole?.light.drivers ?? []).union(.clock) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.PaneDrops", into: &graph) { light, target, graph throws(RenderingError) in
            let size = SIMD2(target.width, target.height)
            let (form, last) = try textures.streamed(Self.self, for: .init(drops.capacity), like: target, by: clock, reading: { _, _ in }, in: frame, into: &graph) { step, form, stream, _, _ in
                plan(of: frame.context.looped(step), size: size, writing: [.form: .texture(form)], stream: stream)
            }
            let given: [effect_drops_role: (any MTLTexture)?] = [.scene: light, .whole: try textures.leveled(graph.texture(of: whole?.light, over: textures, in: frame), into: &graph), .form: form]
            let reading = given.mapValues { image in image.map { image in Pass.Plan.Resource.texture(image) } }
            try graph.encode(plan(of: frame.context.looped(last), size: size, reading: reading, writing: [.picture: .texture(target)]))
        }
    }

    private func plan(
        of step: SimulationStep, size: SIMD2<Int>, reading: [effect_drops_role: Pass.Plan.Resource?] = [:], writing: [effect_drops_role: Pass.Plan.Resource], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let (weather, moved) = (storm.record(), strokes.compactMap { stroke in stroke.part(of: step) })
        let kept: Set<effect_drops_role> = stream == nil ? [] : [.drops, .film]
        return Pass.Plan(size: size, reading: reading, writing: writing, making: kept, stream: stream, step: stream.map { _ in step.index }, library: .bundle(EffectLibrary.bundle)) {
            [drops, whole] request, storage, bytes, refusal in
            moved.withUnsafeBufferPointer { strokes in
                var scene = unsafe effect_drops_scene()
                unsafe (scene.storm, scene.drops, scene.time, scene.elapsed) = (weather, drops, step.time, Float(step.seconds))
                unsafe (scene.strokes, scene.stroke_count, scene.part) = (strokes.baseAddress, UInt32(clamping: strokes.count), whole?.metersOfPane ?? .zero)
                return withUnsafePointer(to: scene) { scene in unsafe effect_drops_plan(scene, request, storage, bytes, refusal) }
            }
        }
    }
}
