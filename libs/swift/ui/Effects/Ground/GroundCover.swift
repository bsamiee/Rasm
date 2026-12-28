public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct GroundCover: Sendable {
    @Init(label: "_") public var plants: [effect_ground_plant] = [.meadow]
    @Init(label: "over") public var cover: effect_ground_cover = .meadow
    @Init(label: "in") public var storm: Storm
    public var snow: effect_ground_snow = .fresh
    public var light: effect_ground_light
    public var terrain: FieldPicture? = nil
    public var density: FieldPicture? = nil
    public var sunlight: FieldPicture? = nil

    public func encode(
        _ textures: EffectTextures, depth: any MTLTexture, from camera: Camera, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) {
        let plan = try plan(over: textures.destination, depth: depth, from: camera, at: frame.context.time) { picture, _ throws(RenderingError) in
            .texture(try graph.opened(picture, over: textures, in: frame))
        }
        try graph.encode(plan)
    }

    public func plan(
        over picture: any MTLTexture, depth: any MTLTexture, from camera: Camera, at time: Double,
        opening open: (FieldPicture, (any MTLDevice)?) throws(RenderingError) -> Pass.Plan.Resource = { picture, device throws(RenderingError) in .texture(try picture.texture(on: device)) }
    ) throws(RenderingError) -> Pass.Plan {
        let (clip, eye) = try placed(camera, over: picture)
        let comparison: scheduling_comparison =
            switch camera.order {
            case .forward: .less_equal
            case .reversed: .greater_equal
            }
        let stated: [effect_ground_cover_role: FieldPicture?] = [.depth: .texture(depth), .terrain: terrain, .density: density, .sunlight: sunlight]
        let fields = try stated.compactMapValues(\.self).mapValues { stated throws(RenderingError) in try open(stated.holding(.data), picture.device) }
        let weather = storm.record()
        return Pass.Plan(
            size: SIMD2(picture.width, picture.height), reading: fields.mapValues(Optional.some), writing: [.picture: .texture(picture)],
            library: .bundle(EffectLibrary.bundle)
        ) { [plants, cover, snow, light] request, storage, bytes, refusal in
            plants.withUnsafeBufferPointer { plants in
                var scene = unsafe effect_ground_cover_scene()
                unsafe (scene.storm, scene.time, scene.cover, scene.snow, scene.light) = (weather, time, cover, snow, light)
                unsafe (scene.plants, scene.plant_count) = (plants.baseAddress, UInt32(clamping: plants.count))
                unsafe (scene.clip, scene.eye, scene.comparison) = (clip, eye, comparison)
                return withUnsafePointer(to: scene) { scene in unsafe effect_ground_cover_plan(scene, request, storage, bytes, refusal) }
            }
        }
    }

    private func placed(_ camera: Camera, over picture: any MTLTexture) throws(RenderingError) -> (clip: packed_float4x4, eye: packed_float3) {
        switch camera.clipFromScene {
        case let clip?:
            let eye = try camera.placed(width: picture.width, height: picture.height).camera.view_to_world.rows.3
            let columns = clip.columns
            let origin = clip * SIMD4(-SIMD3<Float>(camera.origin), 1)
            return (packed_float4x4(rows: (columns.0, columns.1, columns.2, origin)), packed_float3(simd_make_float3(eye)))
        case nil: throw .unmet(.parameters)
        }
    }
}
