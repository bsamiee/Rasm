internal import Algorithms
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import ReconstructionLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Volumes: ComputeEffect {
    @DefaultedCodable public struct Volume: Sendable {
        fileprivate let stated: AuthoredRecord
        public var origin: SIMD3<Float>? = nil
        public var wind: SIMD3<Float> = .zero
        public var turning: Float = 0

        @safe public init(_ form: effect_volume, at origin: SIMD3<Float>? = nil, carriedBy wind: SIMD3<Float> = .zero, turning: Float = 0, reading grids: [FieldMember<effect_volume>] = []) {
            unsafe (stated, self.origin, self.wind, self.turning) = (AuthoredRecord(form, grids), origin, wind, turning)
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
            withUnsafeMutableBytes(of: &record) { bytes in
                grids.enumerated().forEach { index, grid in unsafe bytes.storeBytes(of: UInt32(first + index + 1), toByteOffset: grid.offset + place, as: UInt32.self) }
            }
            return unsafe record
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Shade: Sendable {
        public var depth: FieldPicture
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
        let shaded = shades.flatMap { shade in effect_volume_shade.refusals(of: shade.bias, at: \.bias) }
        let parts: [[RenderingError.Refusal]] = [volumes.flatMap(\.stated.refusals), view.refusals, lamps.flatMap(\.record.refusals), masks.flatMap(\.record.refusals), shaded]
        return Array(parts.joined())
    }

    // --- [PASSES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: linear, of: frame, into: &graph).picture }
        let target = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Volumes")
        let seen = try scene.pictures(over: textures, in: frame, into: &graph)
        let given: [effect_volume_role: Pass.Plan.Resource?] = [.scene: light.map { .texture($0) }, .depth: seen.depth.map { .texture($0) }]
        _ = try graph.encode(settled(by: textures, in: frame, into: &graph).plan(seen: scene.views(of: target).seen, at: frame.context.time, reading: given, writing: [.picture: .texture(target)]))
        try textures.present(target, as: metal_pixel_encoding(encoding: linear, alpha: .premultiplied), in: frame, into: &graph)
    }

    internal func settled(by textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Self {
        func held(_ picture: FieldPicture?) throws(RenderingError) -> FieldPicture? { try graph.texture(of: picture, over: textures, in: frame).map { picture in .texture(picture) } }
        var settled = self
        settled.lamps = try lamps.map { lamp throws(RenderingError) in
            SceneLamp(lamp.record, picture: try held(lamp.picture), profile: try held(lamp.profile?.holding(.data)), emitter: lamp.emitter)
        }
        settled.masks = try masks.map { mask throws(RenderingError) in LightMask(mask.record, picture: try held(mask.picture)) }
        settled.shades = try shades.map { shade throws(RenderingError) in
            var drawn = shade
            drawn.depth = try held(shade.depth.holding(.data)) ?? shade.depth
            return drawn
        }
        return settled
    }

    public func plan(
        seen camera: shading_camera_view, at time: Double = 0, size: SIMD2<Int>? = nil, reading given: [effect_volume_role: Pass.Plan.Resource?] = [:],
        writing: [effect_volume_role: Pass.Plan.Resource] = [:], making: Set<effect_volume_role> = [], averaging accumulation: metal_accumulation = metal_accumulation(),
        after previous: Froxel_grid = Froxel_grid(), following stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let device = writing.values.firstNonNil { target in target.texture?.device } ?? given.values.firstNonNil { picture in picture?.texture?.device }
        let grids = try volumes.flatMap(\.grids).map { grid throws(RenderingError) in try grid.picture.texture(on: device) }
        let pictures: [FieldPicture?] = lamps.flatMap { lamp in [lamp.picture, lamp.profile?.holding(.data)] } + masks.map(\.picture)
        let places = pictures.reductions(0) { place, picture in place + (picture == nil ? 0 : 1) }
        let thrown = try pictures.compactMap(\.self).map { picture throws(RenderingError) in try picture.texture(on: device) }
        let depths = try shades.map { shade throws(RenderingError) in try shade.depth.holding(.data).texture(on: device) }
        let bound: [effect_volume_role: [any MTLTexture]] = [.grid: grids, .lamp: thrown, .shade: depths]
        let numbered = bound.flatMap { first, textures in
            textures.enumerated().compactMap { index, texture -> (effect_volume_role, Pass.Plan.Resource?)? in
                effect_volume_role(rawValue: first.rawValue + UInt32(index)).map { role in (role, .texture(texture)) }
            }
        }
        let views = try zip(shades, depths).map { shade, depth throws(RenderingError) in
            effect_volume_shade(view: try shade.camera.placed(width: depth.width, height: depth.height), lamp: UInt32(clamping: shade.lamp), bias: shade.bias).held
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
            return withExtendedLifetime(arena) { unsafe withUnsafePointer(to: scene.held) { scene in unsafe effect_volume_plan(scene, request, storage, bytes, refusal) } }
        }
    }
}
