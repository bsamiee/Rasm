public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Precipitation: ComputeEffect {
    @Init(label: "_") public var look: effect_precipitation = .rain
    @Init(label: "of") public var storm: Storm
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var amount: Varying = 1
    public var travel: SIMD3<Float> = .zero
    public var lamps: [metal_light] = []

    public var drivers: EffectDriver { .clock }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: linear, of: frame, into: &graph).picture }
        let share = try light == nil ? EffectShare(value: amount.value) : textures.share(of: amount, in: frame, into: &graph)
        let target = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Precipitation")
        let views = try scene.views(of: target)
        let fields: [effect_precipitation_role: (any MTLTexture)?] = [
            .scene: light, .depth: scene.depth, .whole: try textures.leveled(scene.whole?.light, into: &graph), .cover: share.picture, .shelter: storm.shelter?.depth,
            .surroundings: scene.surroundings?.radiance
        ]
        let (storm, shelter, surroundings, time) = (storm.record(raining: share.value), try storm.shelterView(), scene.environment, frame.context.time)
        let plan = Pass.Plan(
            size: SIMD2(target.width, target.height), reading: fields.mapValues { image in image.map { image in .texture(image) } }, writing: [.picture: .texture(target)],
            library: .bundle(EffectLibrary.bundle)
        ) { [look, travel, lamps] request, storage, bytes, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                var scene = unsafe effect_precipitation_scene()
                unsafe (scene.storm, scene.time, scene.look, scene.travel) = (storm, time, look, packed_float3(travel))
                unsafe (scene.view, scene.whole, scene.shelter, scene.surroundings) = (views.seen, views.whole, shelter, surroundings)
                unsafe (scene.lamps, scene.lamp_count, scene.encoding) = (lamps.baseAddress, UInt32(clamping: lamps.count), linear)
                return withUnsafePointer(to: scene) { scene in unsafe effect_precipitation_plan(scene, request, storage, bytes, refusal) }
            }
        }
        _ = try graph.encode(plan)
        try textures.present(target, as: metal_pixel_encoding(encoding: linear, alpha: .premultiplied), in: frame, into: &graph)
    }
}
