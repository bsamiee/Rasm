internal import Containers
internal import Darwin
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Sky: ComputeEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Body: Sendable {
        @Init(label: "_") public var form: effect_sky_body
        public var face: FieldPicture? = nil
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Night: Sendable {
        @Init(label: "_") public var form: effect_sky_night = effect_sky_night.clear
        public var stars: [effect_sky_star] = []
        public var galaxy: FieldPicture? = nil
    }

    @safe @DefaultedCodable public struct Fog: Codable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case stated = "form"
            case colors, glow, follows
        }

        private var stated: AuthoredRecord

        public var colors: FieldPicture
        public var glow: FieldPicture? = nil
        public var follows: Following? = nil

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: Self.CodingKeys.self)
            stated = try unsafe fields.record(.stated, as: effect_sky_fog.self)
            colors = try fields.decode(forKey: .colors)
            glow = try fields.decode(forKey: .glow, default: glow)
            follows = try fields.decode(forKey: .follows, default: follows)
        }

        @safe public init(_ form: effect_sky_fog, in colors: FieldPicture, glow: FieldPicture? = nil) { unsafe (stated, self.colors, self.glow) = (AuthoredRecord(form), colors, glow) }

        public init(
            in colors: FieldPicture, visibility: Float = 300, from start: Float = 10, to end: Float = .infinity, height: Float = .infinity, thickness: Float = 100,
            profile: effect_sky_profile = .falling, toward sun: SIMD3<Float> = SIMD3(0, 1, 0), sunGlow: Float = 0, lean: Float = 0.76, samples: Int = 12
        ) {
            var fog = unsafe effect_sky_fog()
            unsafe (fog.paint.extinction, fog.paint.absorbed) = (.init(x: -1, y: -1, z: -1), 1)
            unsafe (fog.paint.forward, fog.paint.lean, fog.toward) = (sunGlow, lean, .init(simd.normalize(sun)))
            unsafe (fog.extinction, fog.height, fog.thickness, fog.profile) = (log(20) / visibility, height, thickness, profile)
            unsafe (fog.start, fog.cutoff, fog.samples) = (start, end.isFinite ? end : 0, UInt32(clamping: samples))
            self.init(fog, in: colors)
        }

        @safe public var form: effect_sky_fog {
            get { unsafe stated.stated() }
            set { stated = unsafe AuthoredRecord(newValue) }
        }

        fileprivate var refusals: [RenderingError.Refusal] { stated.refusals }

        @unsafe fileprivate func bound(at time: Double, among textures: inout SkyTextures) throws(RenderingError) -> @Sendable (RecordArena) -> effect_sky_fog {
            let named = (colors: try textures.number(of: colors), glow: try glow.map { glow throws(RenderingError) in try textures.number(of: glow) } ?? 0)
            let members: [FieldMember<effect_sky_fog>] = unsafe follows.map { following in unsafe [.varying(\.extinction, following: following)] } ?? []
            let followed = try unsafe textures.followed(form, members, at: time)
            return { [stated] arena in
                var record = unsafe stated.stated(as: effect_sky_fog.self)
                unsafe (record.colors, record.glow, record.pictures) = (named.colors, named.glow, followed?.first ?? 0)
                unsafe record.fields = arena.fields(followed?.chain)
                return unsafe record.held
            }
        }
    }

    @Init(label: "through") public var air: effect_sky_air = effect_sky_air.earth
    public var bodies: [Body] = [Body(effect_sky_body.sun)]
    public var towns: [effect_sky_town] = []
    public var fogs: [Fog] = []
    public var clouds: Clouds? = nil
    public var night: Night? = nil
    public var aurora: AuroraCurtains? = nil
    public var cover: FieldPicture? = nil
    public var shade: Volumes.Shade? = nil
    public var showsBodies: Bool = true
    public var level: Float = 0
    public var samples: Int = 32
    public var exposure: Float = 1.27e-5
    @Init(label: "in") public var scene: EffectScene = EffectScene()

    public init(over place: effect_sky_place, at night: Night? = Night(), stations: [shading_haze] = [], in scene: EffectScene = EffectScene()) {
        var turned = night ?? Night()
        let sky = withUnsafePointer(to: place) { place in
            withUnsafeMutablePointer(to: &turned.form) { form in
                let stated = stations.withUnsafeBufferPointer { rows in unsafe effect_sky_scene_read(place, night.map { _ in unsafe form }, rows.baseAddress, rows.count) }
                let bodies = unsafe RecordLayout.read(stated.bodies, count: Int(stated.count), as: effect_sky_body.self).map { body in Body(body) }
                return unsafe (air: stated.air, bodies: bodies, samples: Int(stated.samples), exposure: stated.exposure)
            }
        }
        self.init(through: sky.air, bodies: sky.bodies, night: night.map { _ in turned }, samples: sky.samples, exposure: sky.exposure, in: scene)
    }

    public var drivers: EffectDriver {
        let moving = (night?.form.twinkle ?? 0) > 0 || aurora?.isMoving == true
        let above: [EffectDriver] = [painted.drivers, clouds?.drivers ?? [], moving ? .clock : []]
        return EffectDriver(above + fogs.compactMap { fog in fog.follows?.field.drivers })
    }

    public var authoredColors: [EffectColor] {
        let fog = fogs.compactMap(\.follows).flatMap(\.authoredColors)
        return painted.authoredColors + (clouds?.authoredColors ?? []) + fog
    }

    private var painted: [FieldPicture] {
        let layers: [[FieldPicture?]] = [bodies.map(\.face), fogs.flatMap { fog in [fog.colors, fog.glow] }, [night?.galaxy, cover, shade?.depth, scene.depth]]
        return layers.joined().compactMap(\.self) + (aurora?.pictures ?? [])
    }

    private var readsContent: Bool {
        let followed = fogs.contains { fog in fog.follows?.field.readsContent == true }
        return painted.readsContent || followed || clouds?.readsContent == true
    }

    private var excess: [RenderingError.Refusal] {
        let counts: [(value: Int, most: Int, name: String)] = [
            (bodies.count, Int(effect_sky_most_bodies), "bodies"), (towns.count, Int(effect_sky_most_towns), "towns"), (fogs.count, Int(effect_sky_most_fogs), "fogs"),
            (night?.stars.count ?? 0, Int(effect_sky_most_stars), "stars")
        ]
        return counts.compactMap { count in RenderingError.Refusal.count(count.value, within: 0...count.most, at: count.name) }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let stated = unsafe [effect_sky_scene.refusals(of: Double(samples), at: \.samples), effect_sky_scene.refusals(of: exposure, at: \.exposure), effect_sky_scene.refusals(of: level, at: \.level)]
        let above: [[RenderingError.Refusal]] = [
            air.refusals, bodies.flatMap(\.form.refusals), towns.flatMap(\.refusals), night?.form.refusals ?? [], aurora?.refusals(in: frame) ?? [], fogs.flatMap(\.refusals), clouds?.refusals ?? []
        ]
        return excess + (stated + above).joined()
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let given: [effect_sky_role: Bool] = [.scene: true, .depth: scene.depth != nil, .aurora: aurora != nil]
        let view = try scene.views(of: frame.pixels, in: frame).seen
        return try readsContent ? .whole : plan(seen: view, at: frame.context.time, size: frame.pixels, reading: .expected(where: given)) { _, _ in .expected }.reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Sky", into: &graph) { light, target, graph throws(RenderingError) in
            let view = try scene.views(of: target.extent, in: frame).seen
            let curtains = try aurora.map { aurora throws(RenderingError) -> any MTLTexture in
                let light = try graph.effectTexture(like: target, label: "Effects.Aurora")
                let curtains = aurora.with { curtains in (curtains.exposure, curtains.radius) = (exposure, air.radius) }
                let plan = try curtains.plan(seen: view, at: frame.context.time, writing: [.light: .texture(light)]) { picture, _ throws(RenderingError) in
                    .texture(try graph.opened(picture, over: textures, in: frame))
                }
                try graph.encode(plan)
                return light
            }
            let depth = try graph.texture(laying: scene.depth?.holding(.data), over: textures, in: frame)
            let cover = try graph.texture(laying: cover?.holding(.data), over: textures, in: frame)
            let given: [effect_sky_role: Pass.Plan.Resource?] = .pictures([.scene: light, .depth: depth, .aurora: curtains, .cover: cover])
            let stream =
                try frame.held == nil
                ? textures.session.resources(of: Self.self, for: .init(target.width, target.height), in: graph) { _ in TimedStream() }.proposed(at: frame.context.time, in: &graph) : nil
            let plan = try plan(seen: view, at: frame.context.time, after: stream?.interval ?? 0, reading: given, writing: [.picture: .texture(target)], following: stream?.stream) {
                picture, _ throws(RenderingError) in .texture(try graph.opened(picture, over: textures, in: frame))
            }
            try graph.encode(plan)
        }
    }

    public func plan(
        seen view: shading_camera_view, at time: Double = 0, after interval: Double = 0, size: SIMD2<Int>? = nil, reading given: [effect_sky_role: Pass.Plan.Resource?] = [:],
        writing: [effect_sky_role: Pass.Plan.Resource] = [:], making: Set<effect_sky_role> = [], encoding: shading_color_encoding = shading_color_encoding(), following stream: Pass.Plan.Stream? = nil,
        opening open: (FieldPicture, (any MTLDevice)?) throws(RenderingError) -> Pass.Plan.Resource = { picture, device throws(RenderingError) in .texture(try picture.texture(on: device)) }
    ) throws(RenderingError) -> Pass.Plan {
        try requireScene()
        let map = writing[.radiance] != nil || making.contains(.radiance)
        let picture = !map || writing[.picture] != nil || writing[.sky] != nil || !making.isDisjoint(with: [.picture, .sky])
        try RenderingError.require(aurora == nil || (!picture || given[.aurora, default: nil] != nil) && (!map || given[.curtains, default: nil] != nil), .requiredInput)
        let device = writing.device(reading: given)
        func held(_ picture: FieldPicture?) throws(RenderingError) -> Pass.Plan.Resource? { try picture.map { picture throws(RenderingError) in try open(picture, device) } }
        var named = try SkyTextures(bound: clouds?.textures ?? [])
        let above = try unsafe clouds?.bound(at: time, after: interval, among: &named)
        let veils = try unsafe fogs.map { fog throws(RenderingError) in try unsafe fog.bound(at: time, among: &named) }
        let faces = try (picture ? bodies : []).map { body throws(RenderingError) in try held(body.face) }
        let rows: [effect_sky_role: [Pass.Plan.Resource?]] = [.faces: faces, .cloud_textures: try named.bound.map { picture throws(RenderingError) in try held(picture) }]
        let numbered = rows.flatMap { first, pictures in
            pictures.enumerated().compactMap { index, picture -> (effect_sky_role, Pass.Plan.Resource?)? in effect_sky_role(rawValue: first.rawValue + UInt32(index)).map { role in (role, picture) } }
        }
        let cast = try shade.map { shade throws(RenderingError) in
            let depth = try open(shade.depth.holding(.data), device)
            return (depth: depth, record: try shade.record(over: depth))
        }
        let stars = night?.stars ?? []
        let own: [effect_sky_role: Pass.Plan.Resource?] = [
            .cover: picture && given[.cover, default: nil] == nil ? try held(cover?.holding(.data)) : nil, .galaxy: try held(night?.galaxy), .stars: stars.isEmpty ? nil : .array(stars),
            .shade: cast?.depth
        ]
        let reading = own.merging(numbered) { _, picture in picture }.merging(given) { own, given in given ?? own }
        let most = writing.values.contains { $0.texture?.pixelFormat == .rgba16Float } ? Float(Float16.greatestFiniteMagnitude) : .infinity
        let build = try unsafe record(seen: view, at: time, under: above, through: veils, shadedBy: cast?.record, encoding: encoding, most: most)
        return unsafe Pass.Plan(effect_sky_plan, size: size, reading: reading, writing: writing, making: making, stream: stream, library: EffectLibrary.planLibrary, record: build)
    }

    public func lighting(
        seen view: shading_camera_view, at time: Double = 0, side: Int = 512, using renderer: Renderer
    ) async throws(RenderingError) -> (radiance: any MTLTexture, lamps: [shading_light]) {
        try requireScene()
        try RenderingError.require(side > 0 && side.nonzeroBitCount == 1, .parameters)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: side, height: side, mipmapped: true)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let radiance = try renderer.device.texture(descriptor)
        let count = bodies.count
        let lights = try count > 0 ? renderer.device.buffer(of: shading_light.self, count: count, options: .storageModeShared) : nil
        let lighting = Pass.recorded("Effects.Sky") { [self] graph throws(RenderingError) in
            let curtains = try aurora.map { aurora throws(RenderingError) -> Pass.Plan.Resource in
                let light = try graph.effectTexture(like: radiance, format: .rgba16Float, label: "Effects.Aurora")
                let sky = aurora.with { curtains in (curtains.exposure, curtains.radius) = (exposure, air.radius) }
                try graph.encode(sky.plan(seen: view, at: time, writing: [.sphere: .texture(light)]))
                return .texture(light)
            }
            var outputs: [effect_sky_role: Pass.Plan.Resource] = [.radiance: .texture(radiance)]
            outputs[.lights] = lights.map { .buffer($0) }
            try graph.encode(plan(seen: view, at: time, reading: [.curtains: curtains], writing: outputs))
        }
        _ = try await renderer.run([lighting])
        return (radiance, try unsafe lights?.rows(of: shading_light.self, count: count) ?? [])
    }

    public func lamps(seen view: shading_camera_view) throws(RenderingError) -> [shading_light] {
        try requireScene()
        let build = try unsafe record(seen: view)
        var lamps = Array(repeating: shading_light(), count: bodies.count)
        let count = RecordArena.with { arena in
            var scene = unsafe build(arena)
            var rows = lamps.mutableSpan
            return unsafe effect_sky_lights_read(&scene, &rows)
        }
        try RenderingError.require(count == bodies.count, .parameters)
        return lamps
    }

    private func requireScene() throws(RenderingError) {
        let steps = unsafe effect_sky_scene.refusals(of: Double(samples), at: \.samples)
        try RenderingError.require(none: excess + effect_sky_air.refusals(of: Double(air.count), at: \.count) + steps)
    }

    @unsafe private func record(
        seen view: shading_camera_view, at time: Double = 0, under above: (@Sendable (RecordArena) -> effect_cloud_drawing)? = nil,
        through veils: [@Sendable (RecordArena) -> effect_sky_fog] = unsafe [], shadedBy cast: effect_volume_shade? = nil, encoding: shading_color_encoding = shading_color_encoding(),
        most: Float = .infinity
    ) throws(RenderingError) -> @Sendable (RecordArena) -> effect_sky_scene {
        let empty = unsafe effect_sky_scene()
        var (discs, cities) = unsafe (empty.bodies, empty.towns)
        let count = try unsafe RecordLayout.copying(bodies.map(\.form).span, into: &discs)
        let townCount = try unsafe RecordLayout.copying(towns.span, into: &cities)
        let stars = night.map { night in
            var stars = night.form
            (stars.count, stars.time) = (UInt32(night.stars.count), Float(time))
            return stars.held
        }
        return { [discs, cities, air, showsBodies, samples, exposure, level] arena in
            let painted = unsafe veils.lazy.map { build in unsafe build(arena) }
            return unsafe effect_sky_scene(
                air: air, bodies: discs, towns: cities, count: count, town_count: townCount, discs: showsBodies ? 1 : 0, samples: UInt32(samples), exposure: exposure, view: view, encoding: encoding,
                most: most, time: Float(time), level: level, fog_count: UInt32(veils.count), clouds: arena.stored(above?(arena)), fogs: arena.buffer(painted), night: arena.stored(stars),
                shade: arena.stored(cast)
            ).held
        }
    }
}
