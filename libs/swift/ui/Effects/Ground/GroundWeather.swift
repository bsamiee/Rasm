public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GroundWeather: ComputeEffect {
    @Init(label: "_") public var ground: effect_ground = .street
    @Init(label: "after") public var storm: Storm
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var light: effect_ground_light = effect_ground_light(direction: packed_float3(x: 0, y: 1, z: 0), sun: packed_float3(x: 0, y: 0, z: 0), sky: packed_float3(x: 1, y: 1, z: 1))
    public var amount: Varying = 1
    public var normals: (any MTLTexture)? = nil
    public var openness: (any MTLTexture)? = nil
    public var sunlight: (any MTLTexture)? = nil
    public var level: Float = 0
    public var steps: UInt32 = 32
    public var settled: (any MTLTexture)? = nil

    public var drivers: EffectDriver { .clock }

    private func record(raining share: Double, at time: Double) -> effect_ground_weather_scene {
        var record = effect_ground_weather_scene()
        (record.storm, record.time, record.ground, record.light, record.level, record.steps) = (storm.record(raining: share), time, ground, light, level, steps)
        return record
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { record(raining: amount.value, at: frame.context.time).refusals + (amount.follows?.field.refusals ?? []) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let (dry, encoding) = try textures.working(in: linear, of: frame, into: &graph)
        let share = try textures.share(of: amount, in: frame, into: &graph)
        let target = try graph.effectTexture(like: dry, format: .rgba16Float, label: "Effects.GroundWeather")
        let views = try scene.views(of: target)
        let fields: [effect_ground_weather_role: (any MTLTexture)?] = [
            .scene: dry, .depth: scene.depth, .whole: try textures.leveled(scene.whole?.light, into: &graph), .whole_depth: scene.whole?.depth, .normals: normals, .sky: openness, .sunlight: sunlight,
            .cover: share.picture, .shelter: storm.shelter?.depth, .surroundings: scene.surroundings?.radiance
        ]
        let written: [effect_ground_weather_role: (any MTLTexture)?] = [.picture: target, .settled: settled]
        var record = record(raining: share.value, at: frame.context.time).held
        (record.view, record.whole, record.shelter, record.surroundings) = (views.seen, views.whole, try storm.shelterView(), scene.environment)
        record.encoding = linear
        let plan = unsafe Pass.Plan(
            effect_ground_weather_plan, record, size: SIMD2(target.width, target.height), reading: fields.mapValues { image in image.map { image in .texture(image) } },
            writing: written.compactMapValues { image in image.map { image in .texture(image) } }, library: .bundle(EffectLibrary.bundle))
        _ = try graph.encode(plan)
        try textures.present(target, as: encoding, in: frame, into: &graph)
    }
}
