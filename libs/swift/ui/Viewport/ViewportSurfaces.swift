internal import Containers
public import Effects
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import ReconstructionLayout
public import Rendering
internal import ShadingLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportSurfaces: Sendable {
    public enum Points: Sendable {
        case positions(any MTLTexture, depths: (any MTLTexture)? = nil)
        case depths(any MTLTexture)

        var texture: any MTLTexture {
            switch self {
            case .positions(let texture, _), .depths(let texture): texture
            }
        }

        func bound<Role: Hashable>(_ positions: Role, _ depths: Role) -> [Role: any MTLTexture] {
            switch self {
            case .positions(let texture, _): [positions: texture]
            case .depths(let texture): [depths: texture]
            }
        }

        func requireGrid(over target: (any MTLTexture)? = nil) throws(RenderingError) {
            let (positions, depth): ((any MTLTexture)?, (any MTLTexture)?) =
                switch self {
                case .positions(let positions, let depths): (positions, depths)
                case .depths(let depths): (nil, depths)
                }
            try RenderingError.requireMatchingExtent([positions, depth].compactMap(\.self), target ?? texture)
            try positions?.requireFormat(.rgba16Float, .rgba32Float)
            try depth?.requireFormat(.r32Float, .depth32Float)
            try RenderingError.require(texture.allows(.shaderRead) && depth?.allows(.shaderRead) != false, .textureUsage(.shaderRead))
        }
    }

    @MemberwiseInit(.public) public struct Reading: Sendable {
        @Init(label: "_") public var measure: viewport_measure = .standard
        public var datum: SIMD3<Double>? = nil
        public var lamps: [SceneLamp] = []
        public var lampOrigin: SIMD3<Double>? = nil
        public var scene: Points? = nil
    }

    public let points: Points
    public var normals: (any MTLTexture)? = nil
    public var identities: (any MTLTexture)? = nil
    public var tint: (any MTLTexture)? = nil
    public var color: (any MTLTexture)? = nil

    public let camera: ViewportCamera
    public var cuts: [ViewportPlane] = []
}

// --- [ROLES]

extension ViewportSurfaces {
    var view: shading_camera_view { get throws(RenderingError) { try views.local } }

    var views: (local: shading_camera_view, whole: shading_camera_view) {
        get throws(RenderingError) {
            try points.requireGrid()
            try RenderingError.requireMatchingExtent([normals, identities].compactMap(\.self), points.texture)
            try identities?.requireFormat(.rg32Uint)
            try normals?.requireFormat(.rgba16Float, .rgba32Float, .rgba8Snorm, .rgba16Snorm)
            return try camera.views(over: points.texture.extent)
        }
    }

    public func withDepths(@ListBuilder<Pass> _ draw: @escaping @Sendable (Self, any MTLTexture) throws(RenderingError) -> [Pass]) throws(RenderingError) -> [Pass] {
        try points.requireGrid()
        return switch points {
        case .positions(_, let depths?), .depths(let depths): try draw(self, depths)
        case .positions(let positions, nil):
            [
                .transient(.plane(.depth32Float, over: positions.extent, usage: [.renderTarget, .shaderRead]), label: "Viewport.Depth") { depths throws(RenderingError) in
                    let paired = Self(points: .positions(positions, depths: depths), normals: normals, identities: identities, tint: tint, color: color, camera: camera, cuts: cuts)
                    let children = try draw(paired, depths)
                    children.isEmpty ? [] : [try camera.depths(of: positions, into: depths)] + children
                }
            ]
        }
    }

    func reading() -> [Pass.Plan.Role: Pass.Plan.Resource?] { reading([viewport_surface_role: (any MTLTexture)?]()) }

    func reading<Role: RawRepresentable<UInt32> & Hashable>(_ own: [Role: (any MTLTexture)?]) -> [Pass.Plan.Role: Pass.Plan.Resource?] {
        var surface = points.bound(viewport_surface_role.positions, .depths)
        surface[.normals] = normals
        surface[.identities] = identities
        return Dictionary(
            uniqueKeysWithValues: surface.map { role, texture in (Pass.Plan.Role(role), texture) } + own.compactMapValues(\.self).map { role, texture in (Pass.Plan.Role(role), texture) }
        ).mapValues { texture in .texture(texture) }
    }

    func writing<Role: RawRepresentable<UInt32> & Hashable>(_ results: [Role: any MTLTexture]) -> [Pass.Plan.Role: Pass.Plan.Resource] {
        Pass.Plan.Role.numbered(results).mapValues { texture in .texture(texture) }
    }
}

// --- [MEASUREMENTS]

extension ViewportSurfaces {
    public func fittedNormals(_ fit: viewport_normal_fit = .scan, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let record = try fit.held.with { record throws(RenderingError) in record.camera = try view }
        return Pass.Plan(unsafe viewport_normal_plan, record, reading: reading(), writing: writing([viewport_normal_role.picture: picture]), library: EffectLibrary.planLibrary)
    }

    public func measured(_ reading: Reading, into values: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try reading.scene?.requireGrid(over: values)
        return try measured(reading, hiding: reading.scene?.bound(.scene, .scene_depths) ?? [:], into: values)
    }

    public func colored(
        by reading: Reading, in colors: ColorScale, lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil, around labels: (any MTLTexture)? = nil, into picture: any MTLTexture,
        resolving context: EffectContext = .idle
    ) -> [Pass] {
        [
            .transient(.plane(.rg32Float, over: picture.extent), label: "Viewport.Measure") { values throws(RenderingError) in
                Pass.plan(try measured(reading, into: values))
                try colors.pass(values, covering: .y, lit: light, around: labels, into: picture, resolving: context)
            }
        ]
    }

    func measured(_ stated: Reading, hiding scenes: [viewport_measure_role: any MTLTexture], into values: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let measure = stated.measure
        try RenderingError.require(none: viewport_measure.refusals(of: measure.reading == .light ? Double(stated.lamps.count) : 0, at: \.lamps))
        let shift = stated.lampOrigin.map { origin in origin - camera.origin } ?? .zero
        let lamps = try (measure.reading == .light ? stated.lamps : []).map { lamp throws(RenderingError) in try lamp.moved(by: shift).binding(on: values.device) }
        let start = stated.datum.map(camera.camera.scene) ?? SIMD3<Float>(measure.origin)
        try RenderingError.require(start.isFinite, .parameters)
        let record = try measure.with { record throws(RenderingError) in
            let isAimed = [.angle, .heading, .reflection, .height].contains(measure.reading) || SIMD3<Float>(measure.axis) != .zero
            record.axis = try isAimed ? measure.axis.unit() : measure.axis
            let axis = SIMD3<Double>(SIMD3<Float>(measure.axis))
            let north = SIMD3<Double>(SIMD3<Float>(measure.north))
            record.north =
                try measure.reading == .heading
                ? packed_float3(SIMD3<Float>(RenderingError.require(ViewportPlane(origin: .zero, normal: axis, across: north)?.across, or: .unmet(.parameters)))) : measure.north
            record.origin = packed_float3(start)
            (record.camera, record.lamps) = (try view, UInt32(lamps.count))
        }
        return unsafe Pass.Plan(
            viewport_measure_plan, reading: reading(scenes), writing: writing([viewport_measure_role.picture: values]), library: EffectLibrary.planLibrary,
            reaching: lamps.flatMap { lamp in lamp.reaching }
        ) { arena in unsafe viewport_measuring(measure: record, lamps: arena.buffer(lamps.map { lamp in lamp.record })) }
    }
}

// --- [LIGHTING]

extension ViewportSurfaces {
    public func toned(
        _ tones: viewport_tone_table, by table: (any MTLTexture)? = nil, measuring values: (any MTLTexture)? = nil, colors: [SIMD4<Float>] = [], into picture: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(none: viewport_identity.refusals(of: Double(colors.count), at: \.material))
        try RenderingError.require(colors.allSatisfy(\.isFinite), .parameters)
        let record = try tones.with { record throws(RenderingError) in
            (record.camera, record.colors) = (try view, UInt32(colors.count))
            record.light = try SIMD3<Float>(tones.light) == .zero ? tones.light : tones.light.unit()
        }
        let inputs: [viewport_tone_role: (any MTLTexture)?] = [.table: table, .color: color, .measure: values, .tint: tint]
        return unsafe Pass.Plan(viewport_tone_plan, reading: reading(inputs), writing: writing([viewport_tone_role.picture: picture]), library: EffectLibrary.planLibrary) { arena in
            unsafe viewport_toning(table: record, colors: arena.buffer(colors))
        }
    }

    public func lit(by light: any MTLTexture, from earlier: Self, as lighting: viewport_lighting, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([earlier.points.texture, earlier.identities].compactMap(\.self), light)
        try earlier.identities?.requireFormat(.rg32Uint)
        let seen = try earlier.camera.measured(from: camera.origin).views(over: light.extent).local
        let record = try lighting.with { record throws(RenderingError) in (record.camera, record.light) = (try view, seen) }
        return try earlier.withDepths { _, depths in
            let inputs: [viewport_lit_role: (any MTLTexture)?] = [.light: light, .light_depths: depths, .light_identities: earlier.identities, .tint: tint, .scene: scene]
            Pass.plan(Pass.Plan(unsafe viewport_lit_plan, record, reading: reading(inputs), writing: writing([viewport_lit_role.picture: picture]), library: EffectLibrary.planLibrary))
        }
    }

    public func relieved(_ relief: viewport_relief, over scene: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let views = try views
        let record = relief.held.with { record in (record.camera, record.whole, record.pixel) = (views.local, views.whole, camera.pixel) }
        return Pass.Plan(
            unsafe viewport_relief_plan, record, reading: reading([viewport_relief_role.color: scene]), writing: writing([viewport_relief_role.picture: picture]), library: EffectLibrary.planLibrary)
    }
}

// --- [VISIBILITY]

extension ViewportSurfaces {
    public func occluded(
        _ occlusion: viewport_occlusion = .standard, over scene: (any MTLTexture)? = nil, bouncing light: (any MTLTexture)? = nil, writing results: [viewport_occlusion_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        let outputs: Set<viewport_occlusion_role> = [.shares, .open, .picture, .bounced]
        try RenderingError.require(!results.isEmpty && outputs.isSuperset(of: results.keys), .requiredInput)
        let record = try occlusion.held.with { record throws(RenderingError) in (record.camera, record.filter.pixel) = (try view, camera.pixel) }
        let inputs: [viewport_occlusion_role: (any MTLTexture)?] = [.scene: scene, .light: light]
        return Pass.Plan(unsafe viewport_occlusion_plan, record, reading: reading(inputs), writing: writing(results), library: EffectLibrary.planLibrary)
    }

    public func shadowed(_ shadow: viewport_shadow = .contact, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let record = try shadow.held.with { record throws(RenderingError) in
            (record.camera, record.sun) = (try view, try shadow.sun.unit())
            record.up = try SIMD3<Float>(shadow.up) == .zero ? shadow.up : shadow.up.unit()
        }
        return Pass.Plan(
            unsafe viewport_shadow_plan, record, reading: reading([viewport_shadow_role.scene: scene]), writing: writing([viewport_shadow_role.picture: picture]), library: EffectLibrary.planLibrary)
    }

    public func mirrored(_ reflection: viewport_reflection = .ground, on plane: ViewportPlane? = .ground, over scene: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan
    {
        let record = try reflection.held.with { record throws(RenderingError) in
            (record.camera, record.plane) = (try view, try (plane ?? .ground).record(from: camera.origin))
            (record.tolerance, record.alignment) = plane == nil ? (.infinity, 0) : (reflection.tolerance, reflection.alignment)
        }
        return Pass.Plan(
            unsafe viewport_reflection_plan, record, reading: reading([viewport_reflection_role.scene: scene]), writing: writing([viewport_reflection_role.picture: picture]),
            library: EffectLibrary.planLibrary)
    }

    public func bounced(
        _ light: any MTLTexture, by occlusion: viewport_occlusion = .standard, over history: reconstruction_frame_history = .live, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil,
        moved objects: [reconstruction_object_motion] = [], seconds: Float? = nil, into picture: any MTLTexture, following stream: Pass.Plan.Stream
    ) throws(RenderingError) -> [Pass] {
        let (size, tile) = (picture.extent, camera.tile)
        try RenderingError.requireMatchingExtent([points.texture, light, identifiers].compactMap(\.self), picture)
        _ = try views
        let motion = try reconstruction_frame_motion(camera.camera, after: previous, over: tile?.whole ?? size, jitter: camera.jitter)
        let seen = tile.map { tile in motion.part(from: shading_kernel_origin(tile.origin), size: size) } ?? motion
        return try withDepths { surface, depths in
            Pass.transient(.plane(.rgba16Float, over: size), label: "Viewport.Bounced") { arriving throws(RenderingError) in
                Pass.plan(try surface.occluded(occlusion, bouncing: light, writing: [.bounced: arriving]))
                Pass.plan(
                    try history.plan(
                        seeing: seen, reading: [.light: arriving, .depth: depths, .normal: normals, .identifiers: identifiers ?? identities], moved: objects, writing: [.picture: picture],
                        seconds: seconds, following: stream))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_occlusion: NativeRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable { public static let storage = measuredStorage }

extension MTLTexture { func requireFormat(_ formats: MTLPixelFormat...) throws(RenderingError) { try RenderingError.require(formats.contains(pixelFormat), .pixelFormat(pixelFormat)) } }
