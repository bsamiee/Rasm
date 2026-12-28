public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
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

    public var drivers: EffectDriver { isMoving ? .clock : [] }
    internal var isMoving: Bool { form.folds.life > 0 || form.curls.life > 0 || form.ray_depth > 0 && form.ray_speed != 0 }

    @unsafe private func record(seen view: shading_camera_view, at time: Double, encoding: shading_color_encoding) -> effect_aurora {
        var aurora = unsafe effect_aurora()
        unsafe (aurora.way_count, aurora.curtains) = (UInt32(clamping: way.count), form)
        unsafe (aurora.green, aurora.red, aurora.nitrogen) = (packed_float3(green), packed_float3(red), packed_float3(nitrogen))
        unsafe (aurora.seconds, aurora.seed) = (time, .init(seed: seed, stream: "sky"))
        unsafe (aurora.axis, aurora.radius) = (packed_float3(axis), radius)
        unsafe aurora.area = current.map { current in SIMD4(Float(current.ground.midX), Float(current.ground.midY), Float(current.ground.width / 2), Float(current.ground.height / 2)) } ?? .zero
        unsafe (aurora.exposure, aurora.samples, aurora.resolution) = (exposure, UInt32(clamping: samples), UInt32(clamping: resolution))
        unsafe (aurora.view, aurora.source, aurora.destination) = (view, encoding, encoding)
        return unsafe aurora
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        unsafe record(seen: shading_camera_view(), at: frame.context.time, encoding: shading_color_encoding()).refusals + RecordRows(way).refusals
    }

    // --- [PASSES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: linear, of: frame, into: &graph).picture }
        let target = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Aurora")
        let seen = try scene.pictures(over: textures, in: frame, into: &graph)
        let given: [effect_aurora_role: Pass.Plan.Resource?] = [.scene: light.map { .texture($0) }, .depth: seen.depth.map { .texture($0) }]
        _ = try graph.encode(plan(seen: scene.views(of: target).seen, at: frame.context.time, reading: given, writing: [.picture: .texture(target)]))
        try textures.present(target, as: metal_pixel_encoding(encoding: linear, alpha: .premultiplied), in: frame, into: &graph)
    }

    public func plan(
        seen view: shading_camera_view, at time: Double = 0, size: SIMD2<Int>? = nil, reading given: [effect_aurora_role: Pass.Plan.Resource?] = [:], writing: [effect_aurora_role: Pass.Plan.Resource],
        encoding: shading_color_encoding = shading_color_encoding()
    ) throws(RenderingError) -> Pass.Plan {
        let device = writing.values.lazy.compactMap(\.texture).first?.device
        let stated: [effect_aurora_role: FieldPicture?] = [.current: current?.electrons, .energy: current?.energy]
        let own = try stated.mapValues { picture throws(RenderingError) in
            try picture.map { picture throws(RenderingError) in Pass.Plan.Resource.texture(try picture.holding(.data).texture(on: device)) }
        }
        let reading = own.merging(given) { own, given in given ?? own }
        return Pass.Plan(size: size, reading: reading, writing: writing, library: .bundle(EffectLibrary.bundle)) { [self] request, storage, bytes, refusal in
            way.map(\.held).withUnsafeBufferPointer { places in
                var aurora = unsafe record(seen: view, at: time, encoding: encoding).held
                unsafe aurora.way = places.baseAddress
                return withUnsafePointer(to: aurora) { aurora in unsafe effect_aurora_plan(aurora, request, storage, bytes, refusal) }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [field_waypoint] {
    public static func curtains(through strokes: [SIMD2<Float>]...) -> Self {
        strokes.reduce(into: []) { way, stroke in
            let first = way.count
            way += stroke.enumerated().map { index, place in
                field_waypoint(
                    position: packed_float3(x: place.x, y: 0, z: place.y), width: 0, facing: packed_float3(x: 0, y: 1, z: 0), pressure: 1, from: index == 0 ? field_none : UInt32(first + index - 1),
                    smoothness: 1)
            }
        }
    }
}
