internal import Algorithms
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

    @safe public struct Fog: Codable, Sendable {
        private enum CodingKeys: CodingKey { case form, colors, glow, follows }

        fileprivate struct Bound: Sendable {
            let colors: UInt32
            let glow: UInt32
            let followed: SkyTextures.Followed?
        }

        private var stated: AuthoredRecord

        public var colors: FieldPicture
        public var glow: FieldPicture? = nil
        public var follows: Following? = nil

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            stated = try DesignParts.of(decoder.userInfo).record(fields.decode(forKey: .form), as: effect_sky_fog.self)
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
            unsafe (fog.paint.forward, fog.paint.lean, fog.toward) = (sunGlow, lean, .init(simd_normalize(sun)))
            unsafe (fog.extinction, fog.height, fog.thickness, fog.profile) = (log(20) / visibility, height, thickness, profile)
            unsafe (fog.start, fog.cutoff, fog.samples) = (start, end.isFinite ? end : 0, UInt32(samples))
            self.init(fog, in: colors)
        }

        @safe public var form: effect_sky_fog {
            get { unsafe stated.stated() }
            set { stated = unsafe AuthoredRecord(newValue) }
        }

        fileprivate var refusals: [RenderingError.Refusal] { stated.refusals }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(stated, forKey: .form)
            try fields.encode(colors, forKey: .colors)
            try fields.encode(glow, forKey: .glow)
            try fields.encode(follows, forKey: .follows)
        }

        fileprivate func bound(at time: Double, among textures: inout SkyTextures) throws(RenderingError) -> Bound {
            let named = (colors: try textures.number(of: colors), glow: try glow.map { glow throws(RenderingError) in try textures.number(of: glow) } ?? 0)
            let members: [FieldMember<effect_sky_fog>] = unsafe follows.map { following in unsafe [.varying(\.extinction, following: following)] } ?? []
            return Bound(colors: named.colors, glow: named.glow, followed: try unsafe textures.followed(form, members, at: time))
        }

        @unsafe fileprivate func record(_ bound: Bound, in arena: RecordArena) -> effect_sky_fog {
            var record = form
            unsafe (record.colors, record.glow, record.pictures) = (bound.colors, bound.glow, bound.followed?.first ?? 0)
            unsafe record.fields = bound.followed.map { followed in unsafe UnsafeRawPointer(arena.copy(followed.record.chain)) }
            return unsafe record.held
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
    public var samples: Int = 32
    public var exposure: Float = 1.27e-5
    @Init(label: "in") public var scene: EffectScene = EffectScene()

    public init(over place: effect_sky_place, at night: Night? = Night(), in scene: EffectScene = EffectScene()) {
        var turned = night ?? Night()
        let stated = withUnsafePointer(to: place) { place in withUnsafeMutablePointer(to: &turned.form) { form in unsafe effect_sky_scene_read(place, night.map { _ in unsafe form }) } }
        let bodies = unsafe RecordLayout.read(stated.bodies, count: Int(stated.count), as: effect_sky_body.self).map { body in Body(body) }
        unsafe self.init(through: stated.air, bodies: bodies, night: night.map { _ in turned }, samples: Int(stated.samples), exposure: stated.exposure, in: scene)
    }

    public var drivers: EffectDriver {
        let twinkles = (night?.form.twinkle ?? 0) > 0
        let above: [EffectDriver] = [painted.drivers, clouds?.drivers ?? [], scene.drivers, aurora?.drivers ?? [], twinkles ? .clock : []]
        return EffectDriver(above + fogs.compactMap { fog in fog.follows?.field.drivers })
    }

    public var authoredColors: [EffectColor] {
        let fog = fogs.compactMap(\.follows).flatMap(\.authoredColors)
        return [painted.authoredColors, scene.authoredColors, clouds?.authoredColors ?? [], aurora?.authoredColors ?? [], fog].flatMap(\.self)
    }

    private var painted: [FieldPicture] {
        let painted: [[FieldPicture?]] = [bodies.map(\.face), fogs.flatMap { fog in [fog.colors, fog.glow] }, [night?.galaxy, cover, shade?.depth]]
        return painted.joined().compactMap(\.self)
    }

    private var readsContent: Bool {
        let followed = fogs.contains { fog in fog.follows?.field.readsContent == true }
        return scene.readsContent || painted.readsContent || followed || clouds?.readsContent == true || aurora?.readsContent == true
    }

    private var excess: [RenderingError.Refusal] {
        let counts: [(value: Int, most: Int, name: String)] = [
            (bodies.count, Int(effect_sky_most_bodies), "bodies"), (towns.count, Int(effect_sky_most_towns), "towns"), (fogs.count, Int(effect_sky_most_fogs), "fogs"),
            (night?.stars.count ?? 0, Int(effect_sky_most_stars), "stars")
        ]
        return counts.compactMap { count in RenderingError.Refusal.count(count.value, within: 0...count.most, at: count.name) }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let stated = unsafe [effect_sky_scene.refusals(of: Double(samples), at: \.samples), effect_sky_scene.refusals(of: exposure, at: \.exposure)]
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
            let view = try scene.views(of: SIMD2(target.width, target.height), in: frame).seen
            let curtains = try aurora.map { aurora throws(RenderingError) -> any MTLTexture in
                let light = try graph.effectTexture(like: target, label: "Effects.Aurora")
                let curtains = aurora.with { curtains in (curtains.exposure, curtains.radius) = (exposure, air.radius) }
                let plan = try curtains.plan(seen: view, at: frame.context.time, writing: [.light: .texture(light)]) { picture, _ throws(RenderingError) in
                    .texture(try graph.opened(picture, over: textures, in: frame))
                }
                try graph.encode(plan)
                return light
            }
            let seen = try scene.pictures(over: textures, in: frame, into: &graph)
            let cover = try graph.texture(laying: cover?.holding(.data), over: textures, in: frame)
            let given: [effect_sky_role: Pass.Plan.Resource?] = .pictures([.scene: light, .depth: seen.depth, .aurora: curtains])
            let drawn = with { sky in sky.cover = cover.map { cover in .texture(cover) } }
            let stream =
                try frame.held == nil
                ? textures.session.resources(of: Self.self, for: .init(target.width, target.height), in: graph) { _ in TimedStream() }.proposed(at: frame.context.time, in: &graph) : nil
            let plan = try drawn.plan(seen: view, at: frame.context.time, after: stream?.interval ?? 0, reading: given, writing: [.picture: .texture(target)], following: stream?.stream) {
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
        let device = writing.values.firstNonNil { made in made.texture?.device }
        func held(_ picture: FieldPicture?) throws(RenderingError) -> Pass.Plan.Resource? { try picture.map { picture throws(RenderingError) in try open(picture, device) } }
        var named = try SkyTextures(bound: clouds?.textures ?? [])
        let above = try clouds?.decks.map { deck throws(RenderingError) in try unsafe named.followed(deck.form, deck.members, at: time) }
        let veils = try fogs.map { fog throws(RenderingError) in try fog.bound(at: time, among: &named) }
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
            .cover: picture ? try held(cover?.holding(.data)) : nil, .galaxy: try held(night?.galaxy), .stars: stars.isEmpty ? nil : .array(stars), .shade: cast?.depth
        ]
        let reading = own.merging(numbered) { _, picture in picture }.merging(given) { own, given in given ?? own }
        let most = writing.values.contains { $0.texture?.pixelFormat == .rgba16Float } ? Float(Float16.greatestFiniteMagnitude) : .infinity
        nonisolated(unsafe) let base = try unsafe base()
        return unsafe Pass.Plan(effect_sky_plan, size: size, reading: reading, writing: writing, making: making, stream: stream, library: EffectLibrary.planLibrary) { [self] arena in
            unsafe record(base, seen: view, at: time, after: interval, under: above, through: veils, shadedBy: cast?.record, encoding: encoding, most: most, in: arena)
        }
    }

    public func lighting(
        seen view: shading_camera_view, at time: Double = 0, side: Int = 512, using renderer: Renderer
    ) async throws(RenderingError) -> (radiance: any MTLTexture, lamps: [shading_light]) {
        try requireScene()
        try RenderingError.require(side > 0 && side.nonzeroBitCount == 1, .parameters)
        func texture(_ format: MTLPixelFormat, levels: Bool) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: levels)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            return try renderer.device.texture(descriptor)
        }
        let curtains = try aurora.map { aurora throws(RenderingError) in
            let light = try texture(.rgba16Float, levels: false)
            let sky = aurora.with { curtains in (curtains.exposure, curtains.radius) = (exposure, air.radius) }
            return (light, try sky.plan(seen: view, at: time, writing: [.sphere: .texture(light)]))
        }
        let radiance = try texture(.rgba32Float, levels: true)
        let count = bodies.count
        let lights = try count > 0 ? renderer.device.buffer(of: shading_light.self, count: count, options: .storageModeShared) : nil
        var outputs: [effect_sky_role: Pass.Plan.Resource] = [.radiance: .texture(radiance)]
        outputs[.lights] = lights.map { .buffer($0) }
        let sky = try plan(seen: view, at: time, reading: [.curtains: curtains.map { .texture($0.0) }], writing: outputs)
        _ = try await renderer.run([curtains.map { Pass.plan($0.1) }, .plan(sky)].compactMap(\.self))
        return (radiance, try unsafe lights?.rows(of: shading_light.self, count: count) ?? [])
    }

    public func lamps(seen view: shading_camera_view) throws(RenderingError) -> [shading_light] {
        try requireScene()
        let expected = bodies.count
        let lamps: [shading_light] = try RecordArena.with { arena throws(RenderingError) in
            var scene = try unsafe record(base(), seen: view, at: 0, after: 0, under: nil, through: [], shadedBy: nil, encoding: shading_color_encoding(), most: .infinity, in: arena)
            return unsafe Array(unsafeUninitializedCapacity: expected) { lights, count in
                let capacity = lights.count
                let written = unsafe Int(effect_sky_lights_read(&scene, lights.baseAddress, capacity))
                count = written == expected ? expected : 0
            }
        }
        try RenderingError.require(lamps.count == expected, .parameters)
        return lamps
    }

    private func requireScene() throws(RenderingError) {
        let steps = unsafe effect_sky_scene.refusals(of: Double(samples), at: \.samples)
        try RenderingError.require(none: excess + effect_sky_air.refusals(of: Double(air.count), at: \.count) + steps)
        try clouds?.admit()
    }

    @unsafe private func base() throws(RenderingError) -> effect_sky_scene {
        var scene = unsafe effect_sky_scene()
        let discs = bodies.map(\.form)
        unsafe scene.count = try unsafe RecordLayout.copying(discs.span, into: &scene.bodies)
        unsafe scene.town_count = try unsafe RecordLayout.copying(towns.span, into: &scene.towns)
        return unsafe scene
    }

    @unsafe private func record(
        _ base: effect_sky_scene, seen view: shading_camera_view, at time: Double, after interval: Double, under above: [SkyTextures.Followed?]?, through veils: [Fog.Bound],
        shadedBy cast: effect_volume_shade?, encoding: shading_color_encoding, most: Float, in arena: RecordArena
    ) -> effect_sky_scene {
        var scene = unsafe base
        unsafe (scene.air, scene.view, scene.encoding, scene.time) = (air, view, encoding, Float(time))
        unsafe (scene.discs, scene.samples, scene.exposure, scene.most) = (showsBodies ? 1 : 0, UInt32(samples), exposure, most)
        var stars = night?.form ?? effect_sky_night()
        (stars.count, stars.time) = (UInt32(night?.stars.count ?? 0), Float(time))
        let painted = unsafe zip(fogs, veils).map { fog, bound in unsafe fog.record(bound, in: arena) }
        let drawing = unsafe above.flatMap { rows in unsafe clouds.map { clouds in unsafe clouds.record(rows, at: time, after: interval, in: arena) } }
        unsafe scene.shade = arena.stored(cast)
        unsafe scene.clouds = arena.stored(drawing)
        unsafe scene.night = arena.stored(night.map { _ in stars.held })
        unsafe (scene.fogs, scene.fog_count) = (arena.buffer(painted), UInt32(painted.count))
        return unsafe scene.held
    }
}
