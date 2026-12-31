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
        let laid = [normals, openness, sunlight, storm.shelter?.depth].compactMap(\.self).readsContent
        let isBounded = !scene.readsContent && !laid && amount.follows?.field.readsContent != true
        return try isBounded ? plan(size: frame.pixels, raining: amount.value, in: frame, reading: .expected(where: given)).reach : .whole
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let own = record(under: shading_weather_storm(), at: frame.context.time).refusals
        return storm.refusals + own + (amount.follows?.field.refusals ?? [])
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try encode(textures, in: frame, settling: nil, into: &graph) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, settling settled: (any MTLTexture)?, into graph: inout PassGraph) throws(RenderingError) {
        try storm.admit()
        let (dry, encoding) = try textures.working(in: shading_color_encoding(), of: frame, into: &graph)
        let share = try textures.share(of: amount, in: frame, into: &graph)
        let target = try graph.effectTexture(like: dry, format: .rgba16Float, label: "Effects.GroundWeather")
        let (seen, shelter) = (try scene.pictures(beside: dry, over: textures, in: frame, into: &graph), try storm.sheltered(by: textures, in: frame, into: &graph))
        let laid: [effect_ground_weather_role: any MTLTexture] = try graph.textures(
            of: [.normals: normals?.holding(.data), .sky: openness?.holding(.data), .sunlight: sunlight?.holding(.data)], over: textures, in: frame)
        let given: [effect_ground_weather_role: (any MTLTexture)?] = [
            .scene: dry, .depth: seen.depth, .whole: seen.whole, .whole_depth: seen.wholeDepth, .cover: share.picture, .shelter: shelter.depth, .surroundings: seen.surroundings
        ]
        let plan = try plan(
            size: SIMD2(target.width, target.height), raining: share.value, in: frame, under: shelter.view, reading: .pictures(given.merging(laid) { given, _ in given }),
            writing: .pictures([.picture: target, .settled: settled]))
        try graph.encode(plan)
        try textures.present(target, as: encoding, in: frame, into: &graph)
    }

    private func plan(
        size: SIMD2<Int>, raining share: Double, in frame: EffectFrame, under shelter: shading_camera_view = shading_camera_view(), reading: [effect_ground_weather_role: Pass.Plan.Resource?],
        writing: [effect_ground_weather_role: Pass.Plan.Resource] = [:]
    ) throws(RenderingError) -> Pass.Plan {
        let views = try scene.views(of: size, in: frame)
        var record = record(under: try storm.record(raining: share), at: frame.context.time).held
        (record.view, record.whole, record.shelter) = (views.seen, views.whole, shelter)
        return unsafe Pass.Plan(effect_ground_weather_plan, record, size: size, reading: reading, writing: writing, library: EffectLibrary.planLibrary)
    }

    private func record(under storm: shading_weather_storm, at time: Double) -> effect_ground_weather_scene {
        var record = effect_ground_weather_scene()
        (record.storm, record.time, record.ground, record.light, record.level, record.steps) = (storm, time, ground, light, level, steps)
        (record.surroundings, record.encoding) = (scene.environment, shading_color_encoding())
        return record
    }
}
