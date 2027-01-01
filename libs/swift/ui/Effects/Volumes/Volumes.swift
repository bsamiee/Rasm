internal import Algorithms
public import EffectsLayout
internal import Encoding
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import ReconstructionLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Volumes: ComputeEffect {
    @DefaultedCodable public struct Volume: Codable, Sendable {
        private enum CodingKeys: CodingKey { case stated, origin, wind, turning }

        fileprivate let stated: AuthoredRecord
        public var origin: SIMD3<Float>? = nil
        public var wind: SIMD3<Float> = .zero
        public var turning: Float = 0

        @safe public init(_ form: effect_volume, at origin: SIMD3<Float>? = nil, carriedBy wind: SIMD3<Float> = .zero, turning: Float = 0, reading grids: [FieldMember<effect_volume>] = unsafe []) {
            unsafe (stated, self.origin, self.wind, self.turning) = (AuthoredRecord(form, grids), origin, wind, turning)
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: Self.CodingKeys.self)
            stated = try unsafe fields.record(.stated, as: effect_volume.self)
            origin = try fields.decode(forKey: .origin)
            wind = try fields.decode(forKey: .wind, default: wind)
            turning = try fields.decode(forKey: .turning, default: turning)
        }

        fileprivate func grids(at index: Int) throws(RenderingError) -> AuthoredRecord {
            let misplaced = stated.members.first { member in member.picture == nil }
            try RenderingError.require(
                none: misplaced.map { member in (member.refusal ?? .init(.unfit, at: stated.layout.path(of: member), stating: "A volume reads grids alone")).within("volumes[\(index)]") })
            return stated
        }

        @unsafe fileprivate func record(at time: Double, in fields: RawSpan, row: Int) -> effect_volume {
            var record = unsafe fields.unsafeLoadUnaligned(fromByteOffset: row * MemoryLayout<effect_volume>.stride, as: effect_volume.self)
            let (travel, turn) = (wind * Float(time), turning * Float(time))
            unsafe (record.place.origin, record.drift) = (origin.map { packed_float3($0) } ?? record.place.origin, packed_float3(SIMD3<Float>(record.drift) + travel))
            unsafe (record.turnover, record.flame.climb, record.flame.churn) = (record.turnover + turn, record.flame.climb + travel.y, record.flame.churn + turn)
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

    public var drivers: EffectDriver {
        let moves = volumes.contains { volume in volume.wind != .zero || volume.turning != 0 }
        return [standing.drivers, scene.drivers, moves ? .clock : []]
    }

    private var pictures: [FieldPicture] { lamps.pictures + masks.compactMap(\.picture) }
    private var standing: [FieldPicture] { volumes.flatMap(\.stated.pictures) + pictures + shades.map(\.depth) }
    public var authoredColors: [EffectColor] { standing.authoredColors + scene.authoredColors }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let forms = volumes.enumerated().flatMap { index, volume in volume.stated.refusals.map { $0.within("volumes[\(index)]") } }
        let cards = masks.enumerated().flatMap { index, mask in mask.record.refusals.map { $0.within("masks[\(index)]") } }
        let shaded = shades.enumerated().flatMap { index, shade in effect_volume_shade.refusals(of: shade.bias, at: \.bias).map { $0.within("shades[\(index)]") } }
        return [forms, view.refusals, lamps.refusals, cards, shaded].flatMap(\.self)
    }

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
        let device = writing.device(reading: given)
        let rows = try volumes.enumerated().map { index, volume throws(RenderingError) in try volume.grids(at: index) }
        let content = try rows.lazy.flatMap(\.pictures).first { picture in picture.source == .content }.map { picture throws(RenderingError) in
            let opened = try open(picture, device)
            let texture = try RenderingError.require(opened.texture, or: .unmet(.requiredInput))
            return (picture: FieldPicture.texture(texture, holds: picture.holds), resource: opened)
        }
        let fields = try rows.first.map { first throws(RenderingError) in
            try unsafe first.followed(by: rows.dropFirst(), alignment: MemoryLayout<effect_volume>.alignment).lowered(under: FieldConditions(content: content?.picture))
        }
        let pictures = self.pictures
        let counts: [(value: Int, most: Int, name: String)] = [
            (volumes.count, Int(effect_volume_most), "volumes"), (lamps.count, Int(effect_volume_most_lamps), "lamps"), (masks.count, Int(shading_light_most_masks), "masks"),
            (shades.count, Int(effect_volume_most_shades), "shades"), (fields?.pictures.count ?? 0, Int(effect_volume_most_grids), "grids"),
            (pictures.count, Int(effect_volume_most_pictures), "pictures"), (sprites, Int(UInt32.max), "sprites")
        ]
        try RenderingError.require(none: counts.compactMap { count in RenderingError.Refusal.count(count.value, within: 0...count.most, at: count.name) })
        let offsets = lamps.reductions(UInt64.zero) { count, lamp in count + UInt64(lamp.pictures.count) }
        let lights = try lamps.enumerated().map { index, lamp throws(RenderingError) in
            try RenderingError.require(lamp.masks.isEmpty, .unfit, at: "lamps[\(index)].masks", stating: "Lamps of volumes share the masks stated beside them, and hold none of their own")
            try lamp.requirePortable(at: "lamps[\(index)]")
            var light = lamp.record
            light.picture.handle = lamp.picture == nil ? 0 : offsets[index] + 1
            light.profile.handle = lamp.profile == nil ? 0 : offsets[index + 1]
            return light.held
        }
        let slots = masks.reductions(offsets.last ?? 0) { count, mask in mask.picture == nil ? count : count + 1 }
        let windows = try masks.enumerated().map { index, mask throws(RenderingError) in
            try mask.requirePortable(at: "masks[\(index)]")
            var window = mask.record
            window.picture.handle = mask.picture == nil ? 0 : slots[index + 1]
            return window.held
        }
        let grids = try (fields?.pictures ?? []).map { picture throws(RenderingError) in
            switch content {
            case let source? where source.picture == picture: source.resource
            default: try open(picture, device)
            }
        }
        let thrown = try pictures.map { picture throws(RenderingError) in try open(picture, device) }
        let depths = try shades.enumerated().map { index, shade throws(RenderingError) in
            try RenderingError.require(lamps.indices.contains(shade.lamp), .unfit, at: "shades[\(index)].lamp", stating: "A shade names one of the \(lamps.count) lamps, counted from 0")
            return try open(shade.depth.holding(.data), device)
        }
        let bound: [effect_volume_role: [Pass.Plan.Resource]] = [.grid: grids, .lamp: thrown, .shade: depths]
        let numbered = try bound.map { first, pictures throws(RenderingError) in
            try pictures.enumerated().map { index, picture throws(RenderingError) in (try Pass.Plan.Role(first, offset: index), Pass.Plan.Resource?.some(picture)) }
        }.joined()
        let views = try zip(shades, depths).map { shade, depth throws(RenderingError) in try shade.record(over: depth).held }
        let reading = Pass.Plan.Role.numbered(given).merging(numbered) { given, _ in given }
        var seen = view
        seen.camera = camera
        return unsafe Pass.Plan(
            effect_volume_plan, size: size, reading: reading, writing: Pass.Plan.Role.numbered(writing), making: Set(making.map { role in Pass.Plan.Role(role) }), stream: stream,
            library: EffectLibrary.planLibrary
        ) { [seen, volumes] arena in
            let records = unsafe fields.flatMap { fields in unsafe arena.buffer(volumes.enumerated().lazy.map { index, volume in unsafe volume.record(at: time, in: fields.bytes.bytes, row: index) }) }
            return unsafe effect_volume_scene(
                view: seen, whole: whole, volume_count: UInt32(volumes.count), volumes: records, lamps: arena.buffer(lights), masks: arena.buffer(windows), shades: arena.buffer(views),
                lamp_count: UInt32(lights.count), mask_count: UInt32(windows.count), shade_count: UInt32(views.count), sprite_capacity: UInt32(sprites), accumulation: accumulation, previous: previous
            ).held
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Value == Pass.Plan.Resource {
    func device(reading inputs: [Key: Value?]) -> (any MTLDevice)? { chain(values, inputs.values.lazy.compactMap(\.self)).firstNonNil { $0.texture?.device ?? $0.buffer?.device } }
}
