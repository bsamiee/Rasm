public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Precipitation: ComputeEffect {
    @Init(label: "_") public var look: effect_precipitation = .rain
    @Init(label: "of") public var storm: Storm
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var amount: Varying = 1
    public var travel: SIMD3<Float> = .zero
    public var crystal: Crystals? = nil
    public var lamps: [SceneLamp] = []

    public var drivers: EffectDriver { [.clock, amount.drivers, scene.drivers, storm.drivers, crystal?.drivers ?? [], lamps.pictures.drivers] }
    public var authoredColors: [EffectColor] { [amount.authoredColors, scene.authoredColors, storm.authoredColors, crystal?.authoredColors ?? [], lamps.pictures.authoredColors].flatMap(\.self) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { storm.refusals + look.refusals + lamps.refusals + (amount.follows?.field.refusals ?? []) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let read = scene.reads(in: frame)
        let given: [effect_precipitation_role: Bool] = [
            .scene: true, .depth: read.depth, .whole: read.whole, .cover: amount.follows != nil, .shelter: storm.shelter != nil, .surroundings: read.surroundings, .crystal: crystal != nil
        ]
        let surveyed = try lamps.surveyed(within: Int(effect_precipitation_most_lamps))
        let isBounded = crystal == nil && !scene.readsContent && amount.follows?.field.readsContent != true && storm.shelter?.depth.source != .content && !lamps.readsContent
        return try isBounded
            ? plan(size: frame.pixels, raining: amount.value, seen: scene.views(of: frame.pixels, in: frame), at: frame.context.time, lit: surveyed, reading: .expected(where: given)).reach : .whole
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try storm.admit()
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Precipitation", into: &graph) { light, target, graph throws(RenderingError) in
            let lit = try graph.lit(lamps, within: Int(effect_precipitation_most_lamps), over: textures, in: frame)
            let share = try textures.share(of: amount, in: frame, into: &graph)
            let size = SIMD2(target.width, target.height)
            let (seen, shelter) = (try scene.pictures(beside: light, over: textures, in: frame, into: &graph), try storm.sheltered(by: textures, in: frame, into: &graph))
            let fields: [effect_precipitation_role: (any MTLTexture)?] = [
                .scene: light, .depth: seen.depth, .whole: seen.whole, .cover: share.picture, .shelter: shelter.depth, .surroundings: seen.surroundings,
                .crystal: try crystal?.ice(of: textures, in: frame, into: &graph)
            ]
            let plan = try plan(
                size: size, raining: share.value, seen: scene.views(of: size, in: frame), under: shelter.view, at: frame.context.time, lit: lit, reading: .pictures(fields),
                writing: [.picture: .texture(target)])
            try graph.encode(plan)
        }
    }

    private func plan(
        size: SIMD2<Int>, raining share: Double, seen views: (seen: shading_camera_view, whole: shading_camera_view), under shelter: shading_camera_view = shading_camera_view(), at time: Double,
        lit lamps: [BoundLamp], reading: [effect_precipitation_role: Pass.Plan.Resource?], writing: [effect_precipitation_role: Pass.Plan.Resource] = [:]
    ) throws(RenderingError) -> Pass.Plan {
        let (storm, surroundings) = (try storm.record(raining: share), scene.environment)
        return unsafe Pass.Plan(effect_precipitation_plan, size: size, reading: reading, writing: writing, library: EffectLibrary.planLibrary, reaching: lamps.flatMap(\.reaching)) {
            [look, travel] arena in
            var scene = unsafe effect_precipitation_scene()
            unsafe (scene.storm, scene.time, scene.look, scene.travel) = (storm, time, look, packed_float3(travel))
            unsafe (scene.view, scene.whole, scene.shelter, scene.surroundings) = (views.seen, views.whole, shelter, surroundings)
            unsafe (scene.lamps, scene.lamp_count, scene.encoding) = (arena.buffer(lamps.lazy.map(\.record)), UInt32(lamps.count), shading_color_encoding())
            return unsafe scene
        }
    }
}
