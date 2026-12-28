public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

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

    public var drivers: EffectDriver {
        let laid = [normals, openness, sunlight].compactMap(\.self).drivers
        return [.clock, laid, amount.drivers, scene.drivers, storm.drivers]
    }

    private func record(raining share: Double, at time: Double) -> effect_ground_weather_scene {
        var record = effect_ground_weather_scene()
        (record.storm, record.time, record.ground, record.light, record.level, record.steps) = (storm.record(raining: share), time, ground, light, level, steps)
        return record
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { record(raining: amount.value, at: frame.context.time).refusals + (amount.follows?.field.refusals ?? []) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try encode(textures, in: frame, settling: nil, into: &graph) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, settling settled: (any MTLTexture)?, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let (dry, encoding) = try textures.working(in: linear, of: frame, into: &graph)
        let share = try textures.share(of: amount, in: frame, into: &graph)
        let target = try graph.effectTexture(like: dry, format: .rgba16Float, label: "Effects.GroundWeather")
        let views = try scene.views(of: target)
        let (seen, shelter) = (try scene.pictures(over: textures, in: frame, into: &graph), try storm.sheltered(by: textures, in: frame, into: &graph))
        let laid: [effect_ground_weather_role: any MTLTexture] = try graph.textures(
            of: [.normals: normals?.holding(.data), .sky: openness?.holding(.data), .sunlight: sunlight?.holding(.data)], over: textures, in: frame)
        let given: [effect_ground_weather_role: (any MTLTexture)?] = [
            .scene: dry, .depth: seen.depth, .whole: seen.whole, .whole_depth: seen.wholeDepth, .cover: share.picture, .shelter: shelter.depth, .surroundings: seen.surroundings
        ]
        let fields = given.compactMapValues(\.self).merging(laid) { given, _ in given }
        let written: [effect_ground_weather_role: (any MTLTexture)?] = [.picture: target, .settled: settled]
        var record = record(raining: share.value, at: frame.context.time).held
        (record.view, record.whole, record.shelter, record.surroundings) = (views.seen, views.whole, shelter.view, scene.environment)
        record.encoding = linear
        let plan = unsafe Pass.Plan(
            effect_ground_weather_plan, record, size: SIMD2(target.width, target.height), reading: fields.mapValues { image in .texture(image) },
            writing: written.compactMapValues { image in image.map { image in .texture(image) } }, library: .bundle(EffectLibrary.bundle))
        _ = try graph.encode(plan)
        try textures.present(target, as: encoding, in: frame, into: &graph)
    }
}
