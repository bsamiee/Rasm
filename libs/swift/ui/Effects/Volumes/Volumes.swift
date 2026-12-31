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

        @safe public init(_ form: effect_volume, at origin: SIMD3<Float>? = nil, carriedBy wind: SIMD3<Float> = .zero, turning: Float = 0, reading grids: [FieldMember<effect_volume>] = unsafe []) {
            unsafe (stated, self.origin, self.wind, self.turning) = (AuthoredRecord(form, grids), origin, wind, turning)
        }

        fileprivate func grids() throws(RenderingError) -> [(offset: Int, picture: FieldPicture)] {
            let slot = try RenderingError.require(
                unsafe MemoryLayout<field_picture_slot>.offset(of: \.slot), or: .refused(.init(.missing, at: "slot", stating: "A picture of a volume holds no number")))
            return try stated.members.map { member throws(RenderingError) in
                switch member.content {
                case .picture(let picture): return (member.offset + slot, picture)
                case .refused(let refusal): throw .refused(refusal)
                case .field, .following, .rows: throw .refused(.init(.unfit, at: stated.layout.path(of: member), stating: "A volume reads grids alone, and this member follows a field"))
                }
            }
        }

        @unsafe fileprivate func record(at time: Double, numbering first: Int, grids: [(offset: Int, picture: FieldPicture)]) -> effect_volume {
            var record = unsafe stated.stated(as: effect_volume.self)
            let travel = wind * Float(time)
            unsafe (record.place.origin, record.drift) = (origin.map { packed_float3($0) } ?? record.place.origin, packed_float3(SIMD3<Float>(record.drift) + travel))
            unsafe (record.turnover, record.flame.climb, record.flame.churn) = (record.turnover + turning * Float(time), record.flame.climb + travel.y, record.flame.churn + turning * Float(time))
            withUnsafeMutableBytes(of: &record) { bytes in
                grids.enumerated().forEach { index, grid in unsafe bytes.storeBytes(of: UInt32(first + index + 1), toByteOffset: grid.offset, as: UInt32.self) }
            }
            return unsafe record
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Shade: Sendable {
        public var depth: FieldPicture
        public var camera: Camera
        public var lamp: Int = 0
        public var bias: Float = 0.01

        func record(over depth: Pass.Plan.Resource) throws(RenderingError) -> effect_volume_shade {
            let size = depth.texture.map { depth in SIMD2(depth.width, depth.height) } ?? .one
            let lit = try RenderingError.require(UInt32(exactly: lamp), or: .refused(.init(.unfit, at: "shade.lamp", stating: "A shade counts its lamp from 0, and \(lamp) names none")))
            return effect_volume_shade(view: try camera.measured(from: .zero).view(width: size.x, height: size.y), lamp: lit, bias: bias)
        }
    }

    @Init(label: "_") public var volumes: [Volume]
    public var lamps: [SceneLamp] = []
    public var masks: [LightMask] = []
    public var shades: [Shade] = []
    @Init(label: "in") public var scene: EffectScene = EffectScene()
    @Init(label: "drawn") public var view: effect_volume_view

    private var pictures: [FieldPicture?] { lamps.flatMap { lamp in [lamp.picture, lamp.profile?.holding(.data)] } + masks.map(\.picture) }

    private var standing: [FieldPicture] { volumes.flatMap(\.stated.pictures) + pictures.compactMap(\.self) + shades.map(\.depth) }

    public var drivers: EffectDriver {
        let moves = volumes.contains { volume in volume.wind != .zero || volume.turning != 0 }
        return [standing.drivers, scene.drivers, moves ? .clock : []]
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
        let isBounded = !scene.readsContent && !standing.readsContent
        return try isBounded ? plan(seen: views.seen, whole: views.whole, at: frame.context.time, size: frame.pixels, reading: .expected(where: given)) { _, _ in .expected }.reach : .whole
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Volumes", into: &graph) { light, target, graph throws(RenderingError) in
            let views = try scene.views(of: SIMD2(target.width, target.height), in: frame)
            let seen = try scene.pictures(over: textures, in: frame, into: &graph)
            let given: [effect_volume_role: Pass.Plan.Resource?] = .pictures([.scene: light, .depth: seen.depth, .whole_depth: seen.wholeDepth])
            let plan = try plan(seen: views.seen, whole: views.whole, at: frame.context.time, reading: given, writing: [.picture: .texture(target)]) { picture, _ throws(RenderingError) in
                .texture(try graph.opened(picture, over: textures, in: frame))
            }
            try graph.encode(plan)
        }
    }

    public func plan(
        seen camera: shading_camera_view, whole: shading_camera_view = shading_camera_view(), at time: Double = 0, size: SIMD2<Int>? = nil,
        reading given: [effect_volume_role: Pass.Plan.Resource?] = [:], writing: [effect_volume_role: Pass.Plan.Resource] = [:], making: Set<effect_volume_role> = [],
        averaging accumulation: reconstruction_accumulation = reconstruction_accumulation(), after previous: reconstruction_froxel_grid = reconstruction_froxel_grid(), sprites: Int = 0,
        following stream: Pass.Plan.Stream? = nil,
        opening open: (FieldPicture, (any MTLDevice)?) throws(RenderingError) -> Pass.Plan.Resource = { picture, device throws(RenderingError) in .texture(try picture.texture(on: device)) }
    ) throws(RenderingError) -> Pass.Plan {
        let device = writing.values.firstNonNil { target in target.texture?.device } ?? given.values.firstNonNil { picture in picture?.texture?.device }
        let fields = try volumes.map { volume throws(RenderingError) in try volume.grids() }
        let counts: [(value: Int, most: Int, name: String)] = [
            (volumes.count, Int(effect_volume_most), "volumes"), (lamps.count, Int(effect_volume_most_lamps), "lamps"), (masks.count, Int(shading_light_most_masks), "masks"),
            (shades.count, Int(effect_volume_most_shades), "shades"), (fields.joined().count, Int(effect_volume_most_grids), "grids"),
            (pictures.compactMap(\.self).count, Int(effect_volume_most_pictures), "pictures"), (sprites, Int(UInt32.max), "sprites")
        ]
        try RenderingError.require(none: counts.compactMap { count in RenderingError.Refusal.count(count.value, within: 0...count.most, at: count.name) })
        let (masked, unlit) = (lamps.firstIndex { lamp in !lamp.masks.isEmpty }, shades.firstIndex { shade in !lamps.indices.contains(shade.lamp) })
        try RenderingError.require(masked == nil, .unfit, at: "lamps[\(masked ?? 0)].masks", stating: "Lamps of volumes share the masks stated beside them, and hold none of their own")
        try RenderingError.require(unlit == nil, .unfit, at: "shades[\(unlit ?? 0)].lamp", stating: "A shade names one of the \(lamps.count) lamps, counted from 0")
        let starts = fields.map(\.count).reductions(0, +)
        let grids = try fields.joined().map { grid throws(RenderingError) in try open(grid.picture, device) }
        let pictures = pictures
        let places = pictures.reductions(0) { place, picture in place + (picture == nil ? 0 : 1) }
        let thrown = try pictures.compactMap(\.self).map { picture throws(RenderingError) in try open(picture, device) }
        let depths = try shades.map { shade throws(RenderingError) in try open(shade.depth.holding(.data), device) }
        let bound: [effect_volume_role: [Pass.Plan.Resource]] = [.grid: grids, .lamp: thrown, .shade: depths]
        let numbered = try bound.map { first, pictures throws(RenderingError) in
            try pictures.enumerated().map { index, picture throws(RenderingError) in (try Pass.Plan.Role(first, offset: index), Pass.Plan.Resource?.some(picture)) }
        }.joined()
        let views = try zip(shades, depths).map { shade, depth throws(RenderingError) in try shade.record(over: depth).held }
        let reading = Pass.Plan.Role.numbered(given).merging(numbered) { given, _ in given }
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
        nonisolated(unsafe) let records = unsafe volumes.enumerated().map { index, volume in unsafe volume.record(at: time, numbering: starts[index], grids: fields[index]) }
        return Pass.Plan(
            size: size, reading: reading, writing: Pass.Plan.Role.numbered(writing), making: Set(making.map { role in Pass.Plan.Role(role) }), stream: stream, library: .bundle(EffectLibrary.bundle)
        ) { [view] request, storage, bytes, refusal in
            let arena = RecordArena()
            var scene = unsafe effect_volume_scene()
            unsafe (scene.view, scene.view.camera, scene.whole) = (view, camera, whole)
            unsafe (scene.accumulation, scene.previous, scene.sprite_capacity) = (accumulation, previous, UInt32(sprites))
            unsafe (scene.volumes, scene.volume_count) = (UnsafePointer(arena.list(records)), UInt32(records.count))
            unsafe (scene.lamps, scene.lamp_count) = (UnsafePointer(arena.list(lights)), UInt32(lights.count))
            unsafe (scene.masks, scene.mask_count) = (UnsafePointer(arena.list(windows)), UInt32(windows.count))
            unsafe (scene.shades, scene.shade_count) = (UnsafePointer(arena.list(views)), UInt32(views.count))
            return withExtendedLifetime(arena) { unsafe withUnsafePointer(to: scene.held) { scene in unsafe effect_volume_plan(scene, request, storage, bytes, refusal) } }
        }
    }
}
