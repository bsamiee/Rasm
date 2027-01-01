internal import Algorithms
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct AuroraCurtains: ComputeEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Current: Sendable {
        @Init(label: "_") public var electrons: FieldPicture
        public var energy: FieldPicture? = nil
        @Init(label: "over") public var ground: CGRect
    }

    @Init(label: "_") public var form: effect_aurora_curtains = .curtain
    @Init(label: "along") public var way: [field_waypoint]
    public var current: Current? = nil
    public var green: SIMD3<Float> = .one
    public var red: SIMD3<Float> = .one
    public var nitrogen: SIMD3<Float> = .one
    public var axis: SIMD3<Float> = .zero
    public var radius: Float = 6.36e6
    public var seed: UInt32 = 0
    public var samples: Int = 160
    public var resolution: Int = 2_048
    public var exposure: Float = 20
    @Init(label: "in") public var scene: EffectScene = EffectScene()

    public var drivers: EffectDriver { [pictures.drivers, scene.depth?.drivers ?? [], isMoving ? .clock : []] }
    public var authoredColors: [EffectColor] { pictures.authoredColors + (scene.depth?.authoredColors ?? []) }

    var pictures: [FieldPicture] { [current?.electrons, current?.energy].compactMap(\.self) }
    var isMoving: Bool { form.folds.life > 0 || form.curls.life > 0 || form.ray_depth > 0 && form.ray_speed != 0 }
    private var excess: RenderingError.Refusal? { .count(way.count, within: (current == nil ? 2 : 0)...Int(field_tree_leaf_limit) / 2, at: "way", of: "waypoints") }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let own = unsafe record(seen: shading_camera_view(), at: frame.context.time, encoding: shading_color_encoding()).refusals
        return [excess].compactMap(\.self) + own + RecordRows(way).refusals
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let given: [effect_aurora_role] = scene.depth == nil ? [.scene] : [.scene, .depth]
        let view = try scene.views(of: frame.pixels, in: frame).seen
        let isBounded = scene.depth?.source != .content && !pictures.readsContent
        return try isBounded ? plan(seen: view, at: frame.context.time, size: frame.pixels, reading: .expected(given)) { _, _ in .expected }.reach : .whole
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Aurora", into: &graph) { light, target, graph throws(RenderingError) in
            let depth = try graph.texture(laying: scene.depth?.holding(.data), over: textures, in: frame)
            let given: [effect_aurora_role: Pass.Plan.Resource?] = .pictures([.scene: light, .depth: depth])
            let view = try scene.views(of: target.extent, in: frame).seen
            let plan = try plan(seen: view, at: frame.context.time, reading: given, writing: [.picture: .texture(target)]) { picture, _ throws(RenderingError) in
                .texture(try graph.opened(picture, over: textures, in: frame))
            }
            try graph.encode(plan)
        }
    }

    public func plan(
        seen view: shading_camera_view, at time: Double = 0, size: SIMD2<Int>? = nil, reading given: [effect_aurora_role: Pass.Plan.Resource?] = [:],
        writing: [effect_aurora_role: Pass.Plan.Resource] = [:], encoding: shading_color_encoding = shading_color_encoding(),
        opening open: (FieldPicture, (any MTLDevice)?) throws(RenderingError) -> Pass.Plan.Resource = { picture, device throws(RenderingError) in .texture(try picture.texture(on: device)) }
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(none: excess)
        try RenderingError.require(none: unsafe effect_aurora.refusals(of: Double(samples), at: \.samples) + effect_aurora.refusals(of: Double(resolution), at: \.resolution))
        let device = writing.device(reading: given)
        let stated: [effect_aurora_role: FieldPicture?] = [.current: current?.electrons, .energy: current?.energy]
        let own = try stated.mapValues { picture throws(RenderingError) in try picture.map { picture throws(RenderingError) in try open(picture.holding(.data), device) } }
        let reading = own.merging(given) { own, given in given ?? own }
        return unsafe Pass.Plan(effect_aurora_plan, size: size, reading: reading, writing: writing, library: EffectLibrary.planLibrary) { [self] arena in
            unsafe record(seen: view, at: time, encoding: encoding, in: arena).held
        }
    }

    @unsafe private func record(seen view: shading_camera_view, at time: Double, encoding: shading_color_encoding, in arena: RecordArena? = nil) -> effect_aurora {
        let ground = current?.ground ?? .zero
        let area = SIMD4<Double>(ground.midX, ground.midY, ground.width / 2, ground.height / 2)
        return unsafe effect_aurora(
            way: arena?.buffer(way.lazy.map(\.held)), way_count: UInt32(clamping: way.count), curtains: form, green: packed_float3(green), red: packed_float3(red), nitrogen: packed_float3(nitrogen),
            seconds: time, seed: .init(seed: seed, stream: "sky"), axis: packed_float3(axis), area: SIMD4<Float>(area), radius: radius, exposure: exposure, samples: UInt32(clamping: samples),
            resolution: UInt32(clamping: resolution), view: view, source: encoding, destination: encoding)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [field_waypoint] {
    public static func curtains(through strokes: [SIMD2<Float>]...) -> Self {
        let offsets = strokes.lazy.reductions(0) { first, stroke in first + stroke.count }
        return zip(strokes, offsets).flatMap { stroke, first in
            stroke.enumerated().map { index, place in
                field_waypoint(
                    position: packed_float3(x: place.x, y: 0, z: place.y), width: 0, facing: packed_float3(x: 0, y: 1, z: 0), pressure: 1, from: index == 0 ? field_none : UInt32(first + index - 1),
                    smoothness: 1)
            }
        }
    }
}
