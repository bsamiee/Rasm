public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Precipitation: ComputeEffect {
    @Init(label: "_") public var look: effect_precipitation = .rain
    @Init(label: "of") public var storm: Storm
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    public var amount: Varying = 1
    public var travel: SIMD3<Float> = .zero
    public var crystal: Crystals? = nil
    public var lamps: [shading_light] = []

    public var drivers: EffectDriver { [.clock, amount.drivers, scene.drivers, storm.drivers, crystal?.drivers ?? []] }

    private func plan(
        size: SIMD2<Int>, raining share: Double, seen views: (seen: shading_camera_view, whole: shading_camera_view), under shelter: shading_camera_view = shading_camera_view(), at time: Double,
        reading: [effect_precipitation_role: Pass.Plan.Resource?], writing: [effect_precipitation_role: Pass.Plan.Resource] = [:]
    ) -> Pass.Plan {
        let (storm, surroundings) = (storm.record(raining: share), scene.environment)
        return Pass.Plan(size: size, reading: reading, writing: writing, library: .bundle(EffectLibrary.bundle)) { [look, travel, lamps] request, storage, bytes, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                var scene = unsafe effect_precipitation_scene()
                unsafe (scene.storm, scene.time, scene.look, scene.travel) = (storm, time, look, packed_float3(travel))
                unsafe (scene.view, scene.whole, scene.shelter, scene.surroundings) = (views.seen, views.whole, shelter, surroundings)
                unsafe (scene.lamps, scene.lamp_count, scene.encoding) = (lamps.baseAddress, UInt32(clamping: lamps.count), shading_color_encoding())
                return withUnsafePointer(to: scene) { scene in unsafe effect_precipitation_plan(scene, request, storage, bytes, refusal) }
            }
        }
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let read = scene.reads(in: frame)
        let given: [effect_precipitation_role: Bool] = [
            .scene: true, .depth: read.depth, .whole: read.whole, .cover: amount.follows != nil, .shelter: storm.shelter != nil, .surroundings: read.surroundings, .crystal: crystal != nil
        ]
        let isBounded = crystal == nil && !scene.readsContent && amount.follows?.field.readsContent != true
        return try isBounded
            ? plan(size: frame.pixels, raining: amount.value, seen: scene.views(of: frame.pixels, in: frame), at: frame.context.time, reading: .expected(given.filter { _, isRead in isRead }.keys))
                .reach : .whole
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Precipitation", into: &graph) { light, target, graph throws(RenderingError) in
            let share = try light == nil ? EffectShare(value: amount.value) : textures.share(of: amount, in: frame, into: &graph)
            let size = SIMD2(target.width, target.height)
            let (seen, shelter) = (try scene.pictures(beside: light, over: textures, in: frame, into: &graph), try storm.sheltered(by: textures, in: frame, into: &graph))
            let fields: [effect_precipitation_role: (any MTLTexture)?] = [
                .scene: light, .depth: seen.depth, .whole: seen.whole, .cover: share.picture, .shelter: shelter.depth, .surroundings: seen.surroundings,
                .crystal: try crystal?.ice(of: textures, in: frame, into: &graph)
            ]
            let plan = try plan(
                size: size, raining: share.value, seen: scene.views(of: size, in: frame), under: shelter.view, at: frame.context.time,
                reading: fields.mapValues { image in image.map { image in .texture(image) } }, writing: [.picture: .texture(target)])
            try graph.encode(plan)
        }
    }
}
