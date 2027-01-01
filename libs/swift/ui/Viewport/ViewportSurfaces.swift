internal import Algorithms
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

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportSurfaces: Sendable {
    public enum Points: Sendable {
        case positions(any MTLTexture, depths: (any MTLTexture)? = nil)
        case depths(any MTLTexture)

        public var texture: any MTLTexture {
            switch self {
            case .positions(let texture, _), .depths(let texture): texture
            }
        }

        public var positions: (any MTLTexture)? {
            switch self {
            case .positions(let positions, _): positions
            case .depths: nil
            }
        }

        public var depths: (any MTLTexture)? {
            switch self {
            case .positions(_, let depths): depths
            case .depths(let depths): depths
            }
        }

        func bound<Role: Hashable>(_ positions: Role, _ depths: Role) -> [Role: any MTLTexture] {
            switch self {
            case .positions(let texture, _): [positions: texture]
            case .depths(let texture): [depths: texture]
            }
        }

        func requireGrid(over target: (any MTLTexture)? = nil) throws(RenderingError) {
            let inputs = [positions, depths].compactMap(\.self)
            try RenderingError.requireMatchingExtent(inputs, target ?? texture)
            try positions?.requireFormat(.rgba16Float, .rgba32Float)
            try depths?.requireFormat(.r32Float, .depth32Float)
            try RenderingError.require(inputs.allSatisfy { $0.allows(.shaderRead) }, .textureUsage(.shaderRead))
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

// --- [ROLES] ---------------------------------------------------------------------------

extension ViewportSurfaces {
    public var textures: [viewport_surface_role: any MTLTexture] {
        [viewport_surface_role.positions: points.positions, .depths: points.depths, .normals: normals, .identities: identities].compactMapValues(\.self)
    }

    var view: shading_camera_view { get throws(RenderingError) { try views().local } }

    func views(from origin: SIMD3<Double>? = nil) throws(RenderingError) -> (local: shading_camera_view, whole: shading_camera_view) {
        try points.requireGrid()
        try RenderingError.requireMatchingExtent([normals, identities].compactMap(\.self), points.texture)
        try identities?.requireFormat(.rg32Uint)
        try normals?.requireFormat(.rgba16Float, .rgba32Float, .rgba8Snorm, .rgba16Snorm)
        try RenderingError.require(origin == nil || origin == camera.origin || points.positions == nil, .parameters)
        return try camera.views(over: points.texture.extent, from: origin)
    }

    public func withDepths(@ListBuilder<Pass> _ draw: @escaping @Sendable (Self, any MTLTexture) throws(RenderingError) -> [Pass]) throws(RenderingError) -> [Pass] {
        try points.requireGrid()
        return switch points {
        case .positions(_, let depths?), .depths(let depths): try draw(self, depths)
        case .positions(let positions, nil):
            [
                .transient(ViewportCamera.depthTarget(over: positions.extent), label: "Viewport.Depth") { depths throws(RenderingError) in
                    let paired = Self(points: .positions(positions, depths: depths), normals: normals, identities: identities, tint: tint, color: color, camera: camera, cuts: cuts)
                    let children = try draw(paired, depths)
                    children.isEmpty ? [] : [try camera.depths(of: positions, into: depths)] + children
                }
            ]
        }
    }

    var surfaceInputs: [Pass.Plan.Role: Pass.Plan.Resource?] {
        var surface = points.bound(viewport_surface_role.positions, .depths)
        surface[.normals] = normals
        surface[.identities] = identities
        return writing(surface)
    }

    func reading<Role: RawRepresentable<UInt32> & Hashable>(_ own: [Role: (any MTLTexture)?]) -> [Pass.Plan.Role: Pass.Plan.Resource?] {
        surfaceInputs.merging(writing(own.compactMapValues(\.self))) { surface, _ in surface }
    }

    func writing<Role: RawRepresentable<UInt32> & Hashable>(_ results: [Role: any MTLTexture]) -> [Pass.Plan.Role: Pass.Plan.Resource] {
        Pass.Plan.Role.numbered(results).mapValues { texture in .texture(texture) }
    }

    func requireTargets(_ targets: some Collection<any MTLTexture>, reading inputs: [(any MTLTexture)?] = [], sampling tables: [(any MTLTexture)?] = []) throws(RenderingError) {
        let fields = inputs.compactMap(\.self)
        let samples = tables.compactMap(\.self)
        try RenderingError.requireMatchingExtent(fields + targets, points.texture, sampling: samples)
        try RenderingError.requireDisjoint([points.texture, normals, identities].compactMap(\.self) + fields + samples, from: targets)
    }
}

// --- [MEASUREMENTS] --------------------------------------------------------------------

extension ViewportSurfaces {
    public func fittedNormals(_ fit: viewport_normal_fit = .scan, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try requireTargets([picture])
        let record = try fit.held.with { record throws(RenderingError) in record.camera = try view }
        return Pass.Plan(unsafe viewport_normal_plan, record, reading: surfaceInputs, writing: writing([viewport_normal_role.picture: picture]), library: EffectLibrary.planLibrary)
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

    public func measured(_ stated: Reading, into values: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let measure = stated.measure
        let scene = measure.reading == .hidden || measure.reading == .seen ? stated.scene : nil
        try scene?.requireGrid(over: values)
        let scenes: [viewport_measure_role: (any MTLTexture)?] = [.scene: scene?.positions, .scene_depths: scene?.depths]
        try requireTargets([values], reading: Array(scenes.values))
        let lights = measure.reading == .light ? stated.lamps : []
        try RenderingError.require(none: viewport_measure.refusals(of: Double(lights.count), at: \.lamps))
        let record = try measure.with { record throws(RenderingError) in
            (record.camera, record.lamps) = (try view, UInt32(lights.count))
            switch measure.reading {
            case .heading:
                let axis = SIMD3<Double>(SIMD3<Float>(measure.axis))
                let north = SIMD3<Double>(SIMD3<Float>(measure.north))
                let frame = try RenderingError.require(ViewportPlane(origin: .zero, normal: axis, across: north), or: .unmet(.parameters))
                record.axis = packed_float3(SIMD3<Float>(frame.normal))
                record.north = packed_float3(SIMD3<Float>(frame.across))
            case .height:
                let start = stated.datum.map(camera.camera.scene) ?? SIMD3<Float>(measure.origin)
                try RenderingError.require(start.isFinite, .parameters)
                record.origin = packed_float3(start)
                record.axis = try measure.axis.unit()
            case .angle, .reflection: record.axis = try measure.axis.unit()
            case .light: record.axis = try measure.axis.unit(allowingZero: true)
            case .depth, .hidden, .seen, .curvature: break
            }
        }
        let shift = stated.lampOrigin.map { $0 - camera.origin } ?? .zero
        let lamps = try lights.map { lamp throws(RenderingError) in
            let placed = shift == .zero ? lamp : lamp.moved(by: shift)
            try RenderingError.require(SIMD3<Float>(placed.record.center).isFinite && placed.masks.allSatisfy { SIMD3<Float>($0.record.center).isFinite }, .parameters)
            return try placed.binding(on: values.device)
        }
        return unsafe Pass.Plan(
            viewport_measure_plan, reading: reading(scenes), writing: writing([viewport_measure_role.picture: values]), library: EffectLibrary.planLibrary, reaching: lamps.flatMap(\.reaching)
        ) { [rows = lamps.map(\.record)] arena in unsafe viewport_measuring(measure: record, lamps: arena.buffer(rows)) }
    }
}

// --- [LIGHTING] ------------------------------------------------------------------------

extension ViewportSurfaces {
    public func toned(
        _ tones: viewport_tone_table, by table: (any MTLTexture)? = nil, measuring values: (any MTLTexture)? = nil, colors: [SIMD4<Float>] = [], into picture: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        try requireTargets([picture], reading: [color, values, tint], sampling: [table])
        try RenderingError.require(none: viewport_identity.refusals(of: Double(colors.count), at: \.material))
        try RenderingError.require(colors.allSatisfy(\.isFinite), .parameters)
        let record = try tones.with { record throws(RenderingError) in
            (record.camera, record.colors) = (try view, UInt32(colors.count))
            record.light = try tones.light.unit(allowingZero: true)
        }
        let inputs: [viewport_tone_role: (any MTLTexture)?] = [.table: table, .color: color, .measure: values, .tint: tint]
        return unsafe Pass.Plan(viewport_tone_plan, reading: reading(inputs), writing: writing([viewport_tone_role.picture: picture]), library: EffectLibrary.planLibrary) { arena in
            unsafe viewport_toning(table: record, colors: arena.buffer(colors))
        }
    }

    public func lit(by light: any MTLTexture, from earlier: Self, as lighting: viewport_lighting, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> [Pass] {
        try requireTargets([picture], reading: [tint, scene], sampling: [light, earlier.points.depths, earlier.identities])
        try RenderingError.requireMatchingExtent([earlier.points.texture, earlier.identities].compactMap(\.self), light)
        try earlier.identities?.requireFormat(.rg32Uint)
        let seen = try earlier.camera.views(over: light.extent, from: camera.origin).local
        let record = try lighting.with { record throws(RenderingError) in (record.camera, record.light) = (try view, seen) }
        return try earlier.withDepths { _, depths in
            let inputs: [viewport_lit_role: (any MTLTexture)?] = [.light: light, .light_depths: depths, .light_identities: earlier.identities, .tint: tint, .scene: scene]
            Pass.plan(Pass.Plan(unsafe viewport_lit_plan, record, reading: reading(inputs), writing: writing([viewport_lit_role.picture: picture]), library: EffectLibrary.planLibrary))
        }
    }

    public func relieved(_ relief: viewport_relief, over scene: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try requireTargets([picture], reading: [scene])
        let views = try views()
        let record = relief.held.with { record in (record.camera, record.whole, record.pixel) = (views.local, views.whole, camera.pixel) }
        return Pass.Plan(
            unsafe viewport_relief_plan, record, reading: reading([viewport_relief_role.color: scene]), writing: writing([viewport_relief_role.picture: picture]), library: EffectLibrary.planLibrary)
    }
}

// --- [VISIBILITY] ----------------------------------------------------------------------

extension ViewportSurfaces {
    public func occluded(
        _ occlusion: viewport_occlusion = .standard, over scene: (any MTLTexture)? = nil, bouncing light: (any MTLTexture)? = nil, writing results: [viewport_occlusion_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        let outputs: Set<viewport_occlusion_role> = [.shares, .open, .picture, .bounced]
        try RenderingError.require(!results.isEmpty && outputs.isSuperset(of: results.keys), .requiredInput)
        try requireTargets(results.values, reading: [scene, light])
        let record = try occlusion.held.with { record throws(RenderingError) in (record.camera, record.filter.pixel) = (try view, camera.pixel) }
        let inputs: [viewport_occlusion_role: (any MTLTexture)?] = [.scene: scene, .light: light]
        return Pass.Plan(unsafe viewport_occlusion_plan, record, reading: reading(inputs), writing: writing(results), library: EffectLibrary.planLibrary)
    }

    public func shadowed(_ shadow: viewport_shadow = .contact, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try requireTargets([picture], reading: [scene])
        let record = try shadow.held.with { record throws(RenderingError) in
            (record.camera, record.sun) = (try view, try shadow.sun.unit())
            record.up = try shadow.up.unit(allowingZero: true)
        }
        return Pass.Plan(
            unsafe viewport_shadow_plan, record, reading: reading([viewport_shadow_role.scene: scene]), writing: writing([viewport_shadow_role.picture: picture]), library: EffectLibrary.planLibrary)
    }

    public func mirrored(_ reflection: viewport_reflection = .ground, on plane: ViewportPlane? = .ground, over scene: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan
    {
        try requireTargets([picture], reading: [scene])
        let record = try reflection.held.with { record throws(RenderingError) in
            record.camera = try view
            switch plane {
            case let plane?: record.plane = try plane.record(from: camera.origin)
            case nil:
                record.plane = try ViewportPlane.ground.record(from: .zero)
                (record.tolerance, record.alignment) = (.infinity, 0)
            }
        }
        return Pass.Plan(
            unsafe viewport_reflection_plan, record, reading: reading([viewport_reflection_role.scene: scene]), writing: writing([viewport_reflection_role.picture: picture]),
            library: EffectLibrary.planLibrary)
    }
}

// --- [RECONSTRUCTION] ------------------------------------------------------------------

extension ViewportSurfaces {
    public func motion(after previous: Camera? = nil) throws(RenderingError) -> reconstruction_frame_motion {
        let current = try view
        let earlier = try previous.map { previous throws(RenderingError) in try ViewportCamera(previous, tile: camera.tile).views(over: points.texture.extent, from: camera.origin).local.camera }
        return reconstruction_frame_motion(current: current, previous: earlier ?? current.camera, objects: 0)
    }

    public func reconstructed(
        over history: reconstruction_frame_history = .live, after previous: Camera? = nil, reading inputs: [reconstruction_history_role: any MTLTexture] = [:],
        moved objects: [reconstruction_object_motion] = [], seconds: Float? = nil, writing results: [reconstruction_history_role: any MTLTexture], following stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> [Pass] {
        let outputs: Set<reconstruction_history_role> = [.motion, .reactive, .picture]
        try RenderingError.require(!results.isEmpty && outputs.isSuperset(of: results.keys), .requiredInput)
        try RenderingError.require(results[.picture] == nil || inputs[.light] != nil, .requiredInput)
        try RenderingError.require(
            inputs.keys.allSatisfy { role in
                switch role {
                case .light, .reflected, .identifiers, .changes, .normal, .diffuse_albedo, .specular_albedo, .roughness, .reflections: true
                case .motion: results[.motion] == nil
                default: false
                }
            }, .parameters)
        let guides: [reconstruction_history_role: (any MTLTexture)?] = [.normal: normals, .identifiers: identities]
        let pictures = inputs.merging(guides.compactMapValues(\.self)) { supplied, _ in supplied }
        try pictures[.identifiers]?.requireFormat(.r32Uint, .rg32Uint)
        let reads = Array(pictures.values) + [points.depths].compactMap(\.self)
        try RenderingError.requireMatchingExtent(reads + results.values, points.texture)
        try RenderingError.requireDisjoint(reads, from: results.values)
        let seen = try motion(after: previous)
        return try withDepths { _, depths throws(RenderingError) in
            let frame = pictures.merging([.depth: depths]) { _, depth in depth }
            Pass.plan(try history.plan(seeing: seen, reading: frame, moved: objects, writing: results, seconds: seconds, following: stream))
        }
    }

    public func bounced(
        _ light: any MTLTexture, by occlusion: viewport_occlusion = .standard, over history: reconstruction_frame_history = .live, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil,
        moved objects: [reconstruction_object_motion] = [], seconds: Float? = nil, into picture: any MTLTexture, following stream: Pass.Plan.Stream
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([points.texture, light], picture)
        return [
            .transient(.plane(.rgba16Float, over: picture.extent), label: "Viewport.Bounced") { arriving throws(RenderingError) in
                let inputs: [reconstruction_history_role: (any MTLTexture)?] = [.light: arriving, .identifiers: identifiers]
                Pass.plan(try occluded(occlusion, bouncing: light, writing: [.bounced: arriving]))
                try reconstructed(over: history, after: previous, reading: inputs.compactMapValues(\.self), moved: objects, seconds: seconds, writing: [.picture: picture], following: stream)
            }
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_occlusion: NativeRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable { public static let storage = measuredStorage }

extension MTLTexture { func requireFormat(_ formats: MTLPixelFormat...) throws(RenderingError) { try RenderingError.require(formats.contains(pixelFormat), .pixelFormat(pixelFormat)) } }

extension RenderingError {
    static func requireDisjoint(_ inputs: [any MTLTexture], from targets: some Collection<any MTLTexture>) throws(Self) {
        try require(targets.indices.allSatisfy { index in !chain(inputs, targets[..<index]).contains { StorageIdentity.overlaps($0, targets[index]) } }, .disjointStorage)
    }
}
