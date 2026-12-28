internal import Algorithms
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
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
                case .field, .following, .rows: nil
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

        internal func record(over depth: Pass.Plan.Resource) throws(RenderingError) -> effect_volume_shade {
            let size = depth.texture.map { depth in SIMD2(depth.width, depth.height) } ?? .one
            return effect_volume_shade(view: try camera.placed(width: size.x, height: size.y), lamp: UInt32(clamping: lamp), bias: bias)
        }
    }

    @Init(label: "_") public var volumes: [Volume]
    public var lamps: [SceneLamp] = []
    public var masks: [LightMask] = []
    public var shades: [Shade] = []
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    @Init(label: "drawn") public var view: effect_volume_view

    private var pictures: [FieldPicture?] { lamps.flatMap { lamp in [lamp.picture, lamp.profile?.holding(.data)] } + masks.map(\.picture) }

    private var standing: [FieldPicture] { volumes.flatMap(\.grids).map(\.picture) + pictures.compactMap(\.self) + shades.map(\.depth) }

    public var drivers: EffectDriver {
        let moves = volumes.contains { volume in volume.wind != .zero || volume.turning != 0 }
        return EffectDriver([standing.drivers, scene.drivers, moves ? .clock : []])
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let shaded = shades.flatMap { shade in effect_volume_shade.refusals(of: shade.bias, at: \.bias) }
        let parts: [[RenderingError.Refusal]] = [volumes.flatMap(\.stated.refusals), view.refusals, lamps.flatMap(\.record.refusals), masks.flatMap(\.record.refusals), shaded]
        return Array(parts.joined())
    }

    // --- [PASSES]

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let read = scene.reads(in: frame)
        let given: [effect_volume_role: Bool] = [.scene: true, .depth: read.depth, .whole_depth: read.wholeDepth]
        let views = try scene.views(of: frame.pixels, in: frame)
        let isBounded = !scene.readsContent && !standing.contains { picture in picture.source == .content }
        return try isBounded
            ? plan(seen: views.seen, whole: views.whole, at: frame.context.time, size: frame.pixels, reading: .expected(given.filter { _, isRead in isRead }.keys)) { _, _ in .expected }.reach : .whole
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Volumes", into: &graph) { light, target, graph throws(RenderingError) in
            let views = try scene.views(of: SIMD2(target.width, target.height), in: frame)
            let seen = try scene.pictures(over: textures, in: frame, into: &graph)
            let given: [effect_volume_role: Pass.Plan.Resource?] = [
                .scene: light.map { .texture($0) }, .depth: seen.depth.map { .texture($0) }, .whole_depth: seen.wholeDepth.map { .texture($0) }
            ]
            let plan = try plan(seen: views.seen, whole: views.whole, at: frame.context.time, reading: given, writing: [.picture: .texture(target)]) { picture, _ throws(RenderingError) in
                .texture(try graph.opened(picture, over: textures, in: frame))
            }
            try graph.encode(plan)
        }
    }

    public func plan(
        seen camera: shading_camera_view, whole: shading_camera_view = shading_camera_view(), at time: Double = 0, size: SIMD2<Int>? = nil, reading given: [effect_volume_role: Pass.Plan.Resource?] = [:],
        writing: [effect_volume_role: Pass.Plan.Resource] = [:], making: Set<effect_volume_role> = [], averaging accumulation: reconstruction_accumulation = reconstruction_accumulation(),
        after previous: reconstruction_froxel_grid = reconstruction_froxel_grid(), sprites: Int = 0, following stream: Pass.Plan.Stream? = nil,
        opening open: (FieldPicture, (any MTLDevice)?) throws(RenderingError) -> Pass.Plan.Resource = { picture, device throws(RenderingError) in .texture(try picture.texture(on: device)) }
    ) throws(RenderingError) -> Pass.Plan {
        let device = writing.values.firstNonNil { target in target.texture?.device } ?? given.values.firstNonNil { picture in picture?.texture?.device }
        let grids = try volumes.flatMap(\.grids).map { grid throws(RenderingError) in try open(grid.picture, device) }
        let pictures = pictures
        let places = pictures.reductions(0) { place, picture in place + (picture == nil ? 0 : 1) }
        let thrown = try pictures.compactMap(\.self).map { picture throws(RenderingError) in try open(picture, device) }
        let depths = try shades.map { shade throws(RenderingError) in try open(shade.depth.holding(.data), device) }
        let bound: [effect_volume_role: [Pass.Plan.Resource]] = [.grid: grids, .lamp: thrown, .shade: depths]
        let numbered = bound.flatMap { first, pictures in
            pictures.enumerated().compactMap { index, picture -> (effect_volume_role, Pass.Plan.Resource?)? in
                effect_volume_role(rawValue: first.rawValue + UInt32(index)).map { role in (role, picture) }
            }
        }
        let views = try zip(shades, depths).map { shade, depth throws(RenderingError) in try shade.record(over: depth).held }
        let reading = given.merging(numbered) { given, _ in given }
        return Pass.Plan(size: size, reading: reading, writing: writing, making: making, stream: stream, library: .bundle(EffectLibrary.bundle)) { [self] request, storage, bytes, refusal in
            let arena = RecordArena()
            func number(_ index: Int) -> shading_texture_picture { shading_texture_picture(handle: pictures[index] == nil ? 0 : UInt64(places[index] + 1)) }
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
            unsafe (scene.view, scene.view.camera, scene.whole) = (view, camera, whole)
            unsafe (scene.accumulation, scene.previous, scene.sprite_capacity) = (accumulation, previous, UInt32(clamping: sprites))
            unsafe (scene.volumes, scene.volume_count) = (arena.list(records).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: records.count))
            unsafe (scene.lamps, scene.lamp_count) = (arena.list(lights).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: lights.count))
            unsafe (scene.masks, scene.mask_count) = (arena.list(windows).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: windows.count))
            unsafe (scene.shades, scene.shade_count) = (arena.list(views).map { first in unsafe UnsafePointer(first) }, UInt32(clamping: views.count))
            return withExtendedLifetime(arena) { unsafe withUnsafePointer(to: scene.held) { scene in unsafe effect_volume_plan(scene, request, storage, bytes, refusal) } }
        }
    }
}
