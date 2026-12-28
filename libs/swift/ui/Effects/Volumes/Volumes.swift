internal import Algorithms
public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ReconstructionLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Volumes: ComputeEffect {
    public struct Volume: Sendable {
        fileprivate let stated: AuthoredRecord
        public var origin: SIMD3<Float>?
        public var wind: SIMD3<Float>
        public var turning: Float

        @safe public init(_ form: effect_volume, at origin: SIMD3<Float>? = nil, carriedBy wind: SIMD3<Float> = .zero, turning: Float = 0, reading grids: [FieldMember<effect_volume>] = []) {
            (stated, self.origin, self.wind, self.turning) = (AuthoredRecord(form, grids), origin, wind, turning)
        }

        fileprivate var grids: [(offset: Int, picture: FieldPicture)] {
            stated.members.compactMap { member in
                switch member.content {
                case .picture(let picture): (member.offset, picture)
                case .field, .rows: nil
                }
            }
        }

        @unsafe fileprivate func record(at time: Double, numbering first: Int) -> effect_volume {
            var record = unsafe stated.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_volume.self) }
            let travel = wind * Float(time)
            unsafe (record.place.origin, record.drift) = (origin.map { packed_float3($0) } ?? record.place.origin, packed_float3(SIMD3(record.drift.x, record.drift.y, record.drift.z) + travel))
            unsafe (record.turnover, record.flame.climb, record.flame.churn) = (record.turnover + turning * Float(time), record.flame.climb + travel.y, record.flame.churn + turning * Float(time))
            let place = unsafe MemoryLayout<field_picture_slot>.offset(of: \.slot) ?? 0
            unsafe withUnsafeMutableBytes(of: &record) { bytes in
                grids.enumerated().forEach { index, grid in unsafe bytes.storeBytes(of: UInt32(first + index + 1), toByteOffset: grid.offset + place, as: UInt32.self) }
            }
            return unsafe record
        }
    }

    @MemberwiseInit(.public) public struct Shade: Sendable {
        public var depth: any MTLTexture
        public var camera: Camera
        public var lamp: Int = 0
        public var bias: Float = 0.01
    }

    @Init(label: "_") public var volumes: [Volume]
    public var lamps: [SceneLamp] = []
    public var masks: [LightMask] = []
    public var shades: [Shade] = []
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    @Init(label: "drawn") public var view: effect_volume_view

    public var drivers: EffectDriver { volumes.contains { volume in volume.wind != .zero || volume.turning != 0 } ? .clock : [] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        volumes.flatMap(\.stated.refusals) + view.refusals + lamps.flatMap(\.record.refusals) + masks.flatMap(\.record.refusals)
            + shades.compactMap { shade in effect_volume_shade.parameter(\.bias)?.refusal(of: Double(shade.bias)) }
    }

    // --- [PASSES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: linear, of: frame, into: &graph).picture }
        let target = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Volumes")
        let given: [effect_volume_role: Pass.Plan.Resource?] = [.scene: light.map { .texture($0) }, .depth: scene.depth.map { .texture($0) }]
        _ = try graph.encode(plan(seen: scene.views(of: target).seen, at: frame.context.time, reading: given, writing: [.picture: .texture(target)]))
        try textures.present(target, as: metal_pixel_encoding(encoding: linear, alpha: .premultiplied), in: frame, into: &graph)
    }

    public func plan(
        seen camera: shading_camera_view, at time: Double = 0, size: SIMD2<Int>? = nil, reading given: [effect_volume_role: Pass.Plan.Resource?] = [:],
        writing: [effect_volume_role: Pass.Plan.Resource] = [:], making: Set<effect_volume_role> = [], averaging accumulation: metal_accumulation = metal_accumulation(),
        after previous: Froxel_grid = Froxel_grid(), following stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let grids = try volumes.flatMap(\.grids).map { grid throws(RenderingError) in
            switch grid.picture.source {
            case .texture(let texture): texture
            case .content, .file, .image, .made: throw .unmet(.requiredInput)
            }
        }
        let pictures = lamps.flatMap { lamp in [lamp.picture, lamp.profile] } + masks.map(\.picture)
        let places = pictures.reductions(0) { place, picture in place + (picture == nil ? 0 : 1) }
        let bound: [effect_volume_role: [any MTLTexture]] = [.grid: grids, .lamp: pictures.compactMap(\.self), .shade: shades.map(\.depth)]
        let numbered: [(effect_volume_role, Pass.Plan.Resource?)] = bound.flatMap { first, textures in
            textures.enumerated().compactMap { index, texture in effect_volume_role(rawValue: first.rawValue + UInt32(index)).map { role in (role, .texture(texture)) } }
        }
        let views = try shades.map { shade throws(RenderingError) in
            effect_volume_shade(view: try shade.camera.placed(width: shade.depth.width, height: shade.depth.height), lamp: UInt32(clamping: shade.lamp), bias: shade.bias).held
        }
        let reading = given.merging(numbered) { given, _ in given }
        return Pass.Plan(size: size, reading: reading, writing: writing, making: making, stream: stream, library: .bundle(EffectLibrary.bundle)) { [self] request, storage, bytes, refusal in
            let arena = RecordArena()
            func number(_ index: Int) -> metal_filtered_texture { metal_filtered_texture(handle: pictures[index] == nil ? 0 : UInt64(places[index] + 1)) }
            let lights = lamps.enumerated().map { index, lamp in
                var light = lamp.record
                (light.picture, light.profile, light.emitter) = (number(2 * index), number(2 * index + 1), 0)
                return light.held
            }
            let windows = masks.enumerated().map { index, mask in
                var window = mask.record
                window.picture = number(2 * lamps.count + index)
                return window.held
            }
            let starts = volumes.reductions(0) { place, volume in place + volume.grids.count }
            let records = unsafe zip(volumes, starts).map { volume, first in unsafe volume.record(at: time, numbering: first) }
            var scene = unsafe effect_volume_scene()
            unsafe (scene.view, scene.view.camera, scene.accumulation, scene.previous) = (view, camera, accumulation, previous)
            unsafe (scene.volumes, scene.volume_count) = (arena.list(records).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: records.count))
            unsafe (scene.lamps, scene.lamp_count) = (arena.list(lights).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: lights.count))
            unsafe (scene.masks, scene.mask_count) = (arena.list(windows).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: windows.count))
            unsafe (scene.shades, scene.shade_count) = (arena.list(views).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: views.count))
            return unsafe withExtendedLifetime(arena) { unsafe withUnsafePointer(to: scene.held) { scene in unsafe effect_volume_plan(scene, request, storage, bytes, refusal) } }
        }
    }
}
