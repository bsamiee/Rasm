internal import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Imaging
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
            func cut(to shared: Range<Double>) -> effect_drops_stroke {
                func place(at time: Double) -> SIMD2<Float> { path.from + (path.to - path.from) * Float((time - during.lowerBound) / (during.upperBound - during.lowerBound)) }
                var part = path
                (part.from, part.to) = (place(at: shared.lowerBound), place(at: shared.upperBound))
                return part
            }
            let shared = during.clamped(to: (step.time - step.seconds)..<step.time)
            return shared.isEmpty ? nil : cut(to: shared)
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

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let rows: [RenderingError.Refusal] = strokes.enumerated().flatMap { index, stroke in stroke.path.refusals.map { refusal in refusal.within("strokes[\(index)]") } }
        return storm.refusals + drops.refusals + rows
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.PaneDrops", into: &graph) { light, target, graph throws(RenderingError) in
            let size = SIMD2(target.width, target.height)
            let key = ComputeEffectSession.Identity(drops.capacity, size, frame.bounds.width, frame.bounds.height)
            let (form, last) = try textures.streamed(Self.self, for: key, like: target, by: clock, reading: { _, _ in }, in: frame, into: &graph) { step, form, stream, _, _ throws(RenderingError) in
                try plan(of: frame.context.looped(step), size: size, writing: [.form: .texture(form)], stream: stream)
            }
            let around = try graph.texture(of: whole?.light, as: shading_color_pixel(space: .extendedLinearSRGB), over: textures, in: frame)
            let reading: [effect_drops_role: Pass.Plan.Resource?] = .pictures([.scene: light, .whole: try graph.leveled(around), .form: form])
            let shown = frame.context.looped(last)
            try graph.encode(try plan(of: SimulationStep(index: shown.index, time: shown.time, seconds: 0), size: size, reading: reading, writing: [.picture: .texture(target)]))
        }
    }

    private func plan(
        of step: SimulationStep, size: SIMD2<Int>, reading: [effect_drops_role: Pass.Plan.Resource?] = [:], writing: [effect_drops_role: Pass.Plan.Resource], stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let (weather, moved) = (try storm.record(), strokes.compactMap { stroke in stroke.part(of: step) })
        let longest = 0.1
        try RenderingError.require(count: moved.count, within: 0...Int(effect_drops_most_strokes), at: "strokes", of: "strokes in one step")
        try RenderingError.require(
            step.seconds <= longest, .refused(.init(clock.stepsPerSecond, outside: 1 / longest...Double.greatestFiniteMagnitude, at: "clock.stepsPerSecond", titled: "The rate of drops")))
        let kept: Set<effect_drops_role> = stream == nil ? [] : [.drops, .film]
        return Pass.Plan(size: size, reading: reading, writing: writing, making: kept, stream: stream, step: stream.map { _ in step.index }, library: EffectLibrary.planLibrary) {
            [drops, whole] request, storage, bytes, refusal in
            moved.withUnsafeBufferPointer { strokes in
                var scene = unsafe effect_drops_scene()
                unsafe (scene.storm, scene.drops, scene.time, scene.elapsed) = (weather, drops, step.time, Float(step.seconds))
                unsafe (scene.strokes, scene.stroke_count, scene.part) = (strokes.baseAddress, UInt32(strokes.count), whole?.metersOfPane ?? .zero)
                return withUnsafePointer(to: scene) { scene in unsafe effect_drops_plan(scene, request, storage, bytes, refusal) }
            }
        }
    }
}
