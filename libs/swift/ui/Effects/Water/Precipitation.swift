public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Precipitation: ComputeEffect {
    @Init(label: "_") public var look: effect_precipitation = .rain
    @Init(label: "of") public var storm: Storm
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var amount: Varying = 1
    public var travel: SIMD3<Float> = .zero
    public var lamps: [metal_light] = []

    public var drivers: EffectDriver { [.clock, amount.drivers, scene.drivers, storm.drivers] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        try textures.lit(in: linear, of: frame, label: "Effects.Precipitation", into: &graph) { light, target, graph throws(RenderingError) in
            let share = try light == nil ? EffectShare(value: amount.value) : textures.share(of: amount, in: frame, into: &graph)
            let views = try scene.views(of: target)
            let (seen, shelter) = (try scene.pictures(over: textures, in: frame, into: &graph), try storm.sheltered(by: textures, in: frame, into: &graph))
            let fields: [effect_precipitation_role: (any MTLTexture)?] = [
                .scene: light, .depth: seen.depth, .whole: seen.whole, .cover: share.picture, .shelter: shelter.depth, .surroundings: seen.surroundings
            ]
            let (storm, surroundings, time) = (storm.record(raining: share.value), scene.environment, frame.context.time)
            let plan = Pass.Plan(
                size: SIMD2(target.width, target.height), reading: fields.mapValues { image in image.map { image in .texture(image) } }, writing: [.picture: .texture(target)],
                library: .bundle(EffectLibrary.bundle)
            ) { [look, travel, lamps] request, storage, bytes, refusal in
                lamps.withUnsafeBufferPointer { lamps in
                    var scene = unsafe effect_precipitation_scene()
                    unsafe (scene.storm, scene.time, scene.look, scene.travel) = (storm, time, look, packed_float3(travel))
                    unsafe (scene.view, scene.whole, scene.shelter, scene.surroundings) = (views.seen, views.whole, shelter.view, surroundings)
                    unsafe (scene.lamps, scene.lamp_count, scene.encoding) = (lamps.baseAddress, UInt32(clamping: lamps.count), linear)
                    return withUnsafePointer(to: scene) { scene in unsafe effect_precipitation_plan(scene, request, storage, bytes, refusal) }
                }
            }
            try graph.encode(plan)
        }
    }
}
