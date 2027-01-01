public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct GroundWeather: ComputeEffect {
    @Init(label: "_") public var ground: effect_ground = .street
    @Init(label: "after") public var storm: Storm
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var light: effect_ground_light = effect_ground_light(direction: packed_float3(x: 0, y: 1, z: 0), sun: packed_float3(x: 0, y: 0, z: 0), sky: packed_float3(x: 1, y: 1, z: 1))
    public var amount: Varying = 1
    public var normals: FieldPicture? = nil
    public var openness: FieldPicture? = nil
    public var sunlight: FieldPicture? = nil
    public var level: Float = 0
    public var steps: UInt32 = 32

    private var inputs: [FieldPicture] { [normals, openness, sunlight].compactMap(\.self) }
    public var drivers: EffectDriver { [.clock, inputs.drivers, amount.drivers, scene.drivers, storm.drivers] }
    public var authoredColors: [EffectColor] { inputs.authoredColors + amount.authoredColors + scene.authoredColors + storm.authoredColors }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let read = scene.reads(in: frame)
        let given: [effect_ground_weather_role: Bool] = [
            .scene: true, .depth: read.depth, .whole: read.whole, .whole_depth: read.wholeDepth, .normals: normals != nil, .sky: openness != nil, .sunlight: sunlight != nil,
            .cover: amount.follows != nil, .shelter: storm.shelter != nil, .surroundings: read.surroundings
        ]
        let isBounded = !scene.readsContent && !inputs.readsContent && storm.shelter?.depth.source != .content && amount.follows?.field.readsContent != true
        return try isBounded ? plan(size: frame.pixels, raining: amount.value, in: frame, reading: .expected(where: given)).reach : .whole
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let own = record(under: shading_weather_storm(), at: frame.context.time).refusals
        return storm.refusals + own + (amount.follows?.field.refusals ?? [])
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try encode(textures, in: frame, settling: nil, into: &graph) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, settling settled: (any MTLTexture)?, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.GroundWeather", into: &graph) { light, target, graph throws(RenderingError) in
            let dry = try RenderingError.require(light, or: .unmet(.requiredInput))
            let share = try textures.share(of: amount, in: frame, into: &graph)
            let seen = try scene.pictures(beside: dry, over: textures, in: frame, into: &graph)
            let shelter = try storm.sheltered(by: textures, in: frame, into: &graph)
            let laid: [effect_ground_weather_role: any MTLTexture] = try graph.textures(
                of: [.normals: normals?.holding(.data), .sky: openness?.holding(.data), .sunlight: sunlight?.holding(.data)], over: textures, in: frame)
            let given: [effect_ground_weather_role: (any MTLTexture)?] = [
                .scene: dry, .depth: seen.depth, .whole: seen.whole, .whole_depth: seen.wholeDepth, .cover: share.picture, .shelter: shelter.depth, .surroundings: seen.surroundings
            ]
            try graph.encode(
                plan(
                    size: target.extent, raining: share.value, in: frame, under: shelter.view, reading: .pictures(given.merging(laid) { given, _ in given }),
                    writing: .pictures([.picture: target, .settled: settled])))
        }
    }

    private func plan(
        size: SIMD2<Int>, raining share: Double, in frame: EffectFrame, under shelter: shading_camera_view = shading_camera_view(), reading: [effect_ground_weather_role: Pass.Plan.Resource?],
        writing: [effect_ground_weather_role: Pass.Plan.Resource] = [:]
    ) throws(RenderingError) -> Pass.Plan {
        let views = try scene.views(of: size, in: frame)
        let record = try record(under: storm.record(raining: share), at: frame.context.time, seen: views.seen, whole: views.whole, shelter: shelter).held
        return unsafe Pass.Plan(effect_ground_weather_plan, record, size: size, reading: reading, writing: writing, library: EffectLibrary.planLibrary)
    }

    private func record(
        under storm: shading_weather_storm, at time: Double, seen: shading_camera_view = .init(), whole: shading_camera_view = .init(), shelter: shading_camera_view = .init()
    ) -> effect_ground_weather_scene {
        effect_ground_weather_scene(
            time: time, surroundings: scene.environment, storm: storm, ground: ground, view: seen, whole: whole, shelter: shelter, light: light, level: level, steps: steps, encoding: .init())
    }
}
