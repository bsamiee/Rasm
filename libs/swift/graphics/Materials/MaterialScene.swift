internal import Algorithms
internal import Concurrency
internal import Denoising
public import MaterialsLayout
internal import MemberwiseInit
public import Meshes
@unsafe @preconcurrency public import Metal
public import OrderedCollections
public import ParametersLayout
public import Rendering
public import SchedulingLayout
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialSurface: Sendable {
    case uniform(material_texel)
    case baked(MaterialMaps)
    case program(MaterialProgram, extent: SIMD2<Float> = .zero, corner: SIMD2<Float> = .zero, texels: Int = 0, environment: MaterialProgram.Environment? = nil, instance: MaterialBake.Instance? = nil)

    fileprivate var library: MaterialLibrary? {
        switch self {
        case .uniform, .baked: nil
        case .program(let program, _, _, _, _, _): program.library
        }
    }

    @unsafe fileprivate func record(in library: MaterialLibrary, identity: UInt32, depth: Float, arena: RecordArena) throws(RenderingError) -> material_surface {
        var surface = unsafe material_surface()
        unsafe surface.identity = identity
        unsafe surface.depth = arena.stored(depth)
        switch self {
        case .uniform(let texel): unsafe surface.texel = texel
        case .baked(let maps):
            unsafe surface.texel = maps.uniform
            unsafe surface.rows = try maps.rows.map(library.unretained)
            unsafe surface.row_mask = maps.rowMask
            unsafe surface.extent = maps.extent
        case .program(let program, let extent, let corner, let texels, let environment, let instance):
            try library.require(program.library)
            unsafe surface.program = program.handle
            unsafe surface.environment = try arena.lowered(environment, in: library)
            unsafe surface.instance = try arena.lowered(instance, in: library)
            unsafe surface.extent = extent
            unsafe surface.corner = corner
            unsafe surface.texels = UInt32(clamping: texels)
        }
        return unsafe surface
    }
}

extension MaterialSurface: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        switch (one, other) {
        case (.uniform(let texel), .uniform(let second)): identical(texel, second)
        case (.baked(let maps), .baked(let others)): maps == others
        case (.program(let program, let extent, let corner, let texels, let environment, let instance), .program(let second, let width, let origin, let count, let surroundings, let copy)):
            program === second && (extent, corner, texels) == (width, origin, count) && environment == surroundings && instance == copy
        case (.uniform, _), (.baked, _), (.program, _): false
        }
    }
}

// --- [LIGHTING]

@safe public final class Studio: Sendable {
    @MemberwiseInit(.public) public struct Map: Sendable {
        public var backdrop: shading_light_studio = .photographic
        public var panorama: (any MTLTexture)? = nil
        public var radiance: (any MTLTexture)? = nil
        public var turn: packed_quaternion = .zero
        public var gain: SIMD3<Float> = SIMD3(repeating: 1)
    }

    @MemberwiseInit(.public) public struct Surroundings: Sendable {
        public var reflection: Map? = nil
        public var background: Map? = nil
        public var backdrop: shading_light_studio = .photographic
        public var panorama: (any MTLTexture)? = nil
        public var radiance: (any MTLTexture)? = nil
        public var turn: packed_quaternion = .zero
        public var gain: SIMD3<Float> = SIMD3(repeating: 1)
        public var sun: Float = 0
        public var masks: [LightMask] = []
        public var size: Float = 0
        public var side: UInt32 = 0
        public var filteredSide: UInt32 = 0
    }

    public struct Environment: Sendable {
        public let record: shading_light_environment
        public let sun: shading_light
        public let radiance: any MTLTexture
        public let filtered: any MTLTexture
    }

    let library: MaterialLibrary
    let handle: material_lighting
    private let edits = Mutex<UInt64>(0)

    private init(_ rig: UnsafePointer<material_light_sources>?, in library: MaterialLibrary) throws(RenderingError) {
        self.library = library
        unsafe handle = try library.runtime.made { lighting, error in unsafe library.runtime.lighting_create(library.handle, rig, lighting, error) }
    }

    @unsafe private static func rig(_ lamps: [SceneLamp], in surroundings: Surroundings, library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> UnsafePointer<material_light_sources>?
    {
        let emitters = lamps.compactMap(\.emitter)
        let places = lamps.reductions(0) { place, lamp in place + (lamp.emitter == nil ? 0 : 1) }
        func handle(_ picture: FieldPicture?) throws(RenderingError) -> shading_texture_picture {
            let handle = try picture.map { picture throws(RenderingError) in
                let texture = try picture.texture(on: library.device)
                arena.keep(texture)
                return try unsafe UInt64(UInt(bitPattern: library.unretained(texture).toOpaque()))
            }
            return shading_texture_picture(handle: handle ?? 0)
        }
        let masks = try surroundings.masks.map { mask throws(RenderingError) in
            var record = mask.record
            record.picture = try handle(mask.picture)
            return record
        }
        let records = try zip(lamps, places).map { entry throws(RenderingError) in
            let (lamp, place) = entry
            var record = lamp.record
            (record.picture, record.profile) = (try handle(lamp.picture), try handle(lamp.profile?.holding(.data)))
            record.emitter = lamp.emitter == nil ? 0 : UInt32(place + 1)
            return record
        }
        func stated(_ map: Map) throws(RenderingError) -> material_surroundings {
            var scene = unsafe material_surroundings()
            unsafe scene.panorama = try map.panorama.map(library.unretained)
            unsafe scene.radiance = try map.radiance.map(library.unretained)
            unsafe (scene.backdrop, scene.turn, scene.gain, scene.enabled) = (map.backdrop, map.turn, packed_float3(map.gain), 1)
            return unsafe scene
        }
        var rig = unsafe material_light_sources()
        unsafe rig.reflection = try surroundings.reflection.map(stated) ?? material_surroundings()
        unsafe rig.background = try surroundings.background.map(stated) ?? material_surroundings()
        unsafe (rig.lights.first, rig.lights.count) = (arena.buffer(records), UInt32(records.count))
        unsafe (rig.masks.first, rig.masks.count) = (arena.buffer(masks), UInt32(masks.count))
        unsafe (rig.emitters.first, rig.emitters.count) = (arena.buffer(emitters), UInt32(emitters.count))
        unsafe rig.panorama = try surroundings.panorama.map(library.unretained)
        unsafe rig.radiance = try surroundings.radiance.map(library.unretained)
        unsafe (rig.backdrop, rig.turn, rig.gain) = (surroundings.backdrop, surroundings.turn, packed_float3(surroundings.gain))
        unsafe (rig.sun, rig.size, rig.side, rig.filtered_side) = (surroundings.sun, surroundings.size, surroundings.side, surroundings.filteredSide)
        return unsafe arena.stored(rig)
    }

    public convenience init(_ lamps: [SceneLamp], in surroundings: Surroundings = Surroundings(), library: MaterialLibrary) throws(RenderingError) {
        let arena = RecordArena()
        defer { withExtendedLifetime((arena, lamps, surroundings)) {} }
        try unsafe self.init(Self.rig(lamps, in: surroundings, library: library, arena: arena), in: library)
    }

    public convenience init(_ lamps: [shading_light], in surroundings: Surroundings = Surroundings(), library: MaterialLibrary) throws(RenderingError) {
        try self.init(lamps.map { lamp in SceneLamp(lamp) }, in: surroundings, library: library)
    }

    public convenience init(_ sky: (radiance: any MTLTexture, lamps: [shading_light]), library: MaterialLibrary) throws(RenderingError) {
        try self.init(sky.lamps, in: Surroundings(radiance: sky.radiance), library: library)
    }

    public convenience init(in library: MaterialLibrary) throws(RenderingError) { try unsafe self.init(nil, in: library) }

    public convenience init(_ rig: shading_light_rig, in library: MaterialLibrary) throws(RenderingError) {
        let placed = unsafe rig.placed()
        try self.init(placed.lamps, in: Surroundings(backdrop: placed.surroundings, masks: placed.masks), library: library)
    }

    public convenience init(_ rig: MaterialLibrary.Preset, in library: MaterialLibrary) throws(RenderingError) {
        try unsafe RenderingError.require(rig.record.count == MemoryLayout<shading_light_rig>.size, .parameters)
        defer { withExtendedLifetime(rig) {} }
        try unsafe self.init(rig.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shading_light_rig.self) }, in: library)
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.lighting_destroy(handle) } }

    public func edit(_ lamps: [SceneLamp], in surroundings: Surroundings = Surroundings()) throws(RenderingError) {
        let arena = RecordArena()
        defer { withExtendedLifetime((self, arena, lamps, surroundings)) {} }
        let rig = try unsafe Self.rig(lamps, in: surroundings, library: library, arena: arena)
        try edits.withLock { count throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.lighting_edit(handle, rig, error) }
            count += 1
        }
    }

    public var revision: UInt64 { edits.withLock(\.self) }

    public var lamps: [shading_light] {
        edits.withLock { _ in
            let rig = unsafe library.runtime.lighting_sources_read(handle)
            return unsafe Array(UnsafeBufferPointer(start: rig.lights.first, count: Int(rig.lights.count)))
        }
    }

    public var environment: Environment {
        edits.withLock { _ in
            var maps = [Unmanaged<any MTLTexture>?](repeating: nil, count: 2)
            var sun = shading_light()
            let record = unsafe maps.withUnsafeMutableBufferPointer { maps in
                unsafe maps.withMemoryRebound(to: (any MTLTexture)?.self) { maps in
                    unsafe library.runtime.lighting_environment_read(handle, maps.baseAddress, maps.baseAddress.map { first in unsafe first + 1 }, &sun)
                }
            }
            func map(_ held: Unmanaged<any MTLTexture>?) -> any MTLTexture {
                switch held {
                case let held?: unsafe held.takeUnretainedValue()
                case nil: preconditionFailure("A lighting holds both of its maps")
                }
            }
            return unsafe Environment(record: record, sun: sun, radiance: map(maps[0]), filtered: map(maps[1]))
        }
    }
}

// --- [SCENES]

@safe public final class MaterialScene: Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Strands: Sendable {
        @Init(label: "_") public var points: [material_strand_point]
        public var segments: [UInt32]
        public var fiber: shading_surface_fiber = .hair
    }

    @safe @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Mesh: Sendable {
        @Init(label: "_") public var positions: [packed_float3]
        public var triangles: [UInt32]
        public var normals: [packed_float3]?
        public var coordinates: [packed_float2]?
        public var slots: [UInt32]?
        public var parts: [UInt32]?
        public var frame: mesh_frame?
        @Init(.ignore) private var lent: (@Sendable () -> mesh_body)? = nil

        @unsafe public init(lending body: @escaping @Sendable () -> mesh_body, frame: mesh_frame? = nil) {
            self.init([], triangles: [], frame: frame)
            unsafe lent = body
        }

        @unsafe func record(in arena: RecordArena) -> mesh_body {
            switch unsafe lent {
            case let lent?:
                var body = unsafe lent()
                unsafe body.frame = arena.stored(frame) ?? body.frame
                return unsafe body
            case nil: return unsafe stated(in: arena)
            }
        }

        @unsafe private func stated(in arena: RecordArena) -> mesh_body {
            unsafe mesh_body(
                positions: arena.buffer(positions), vertex_count: positions.count, triangles: arena.buffer(triangles), triangle_count: triangles.count / 3, normals: normals.flatMap(arena.buffer),
                coordinates: coordinates.flatMap(arena.buffer), slots: slots.flatMap(arena.buffer), parts: parts.flatMap(arena.buffer), frame: arena.stored(frame))
        }
    }

    public struct Shape: @unsafe LibraryRecord, Sendable {
        public enum Form: Sendable {
            case plane
            case sphere
            case cube
            case positions(any MTLTexture)
            case mesh(Mesh)
            case strands(Strands)
        }

        public var surfaces: [MaterialSurface]
        public var identities: [UInt32]
        public var form: Form
        public var cells: UInt32 = 0
        public var origin: SIMD2<Float> = .zero
        public var size: SIMD2<Float> = .zero
        public var depth: Float = 1
        public var thickness: Float = 0
        public var rounding: Float = 0.1
        public var center: SIMD3<Float> = .zero
        public var turn: packed_quaternion = .zero
        public var object: UInt32 = 0
        public var cut: UInt32 = 0
        public var contents: UInt64 = 0

        public init(_ surfaces: [MaterialSurface], as form: Form, identities: [UInt32] = []) {
            self.surfaces = surfaces
            self.form = form
            self.identities = identities
        }

        public init(_ surface: MaterialSurface, as form: Form) { self.init([surface], as: form) }

        fileprivate var library: MaterialLibrary? { surfaces.lazy.compactMap(\.library).first }

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_shape {
            let records = try unsafe surfaces.enumerated().map { entry throws(RenderingError) in
                try unsafe entry.element.record(in: library, identity: identities.indices.contains(entry.offset) ? identities[entry.offset] : 0, depth: depth, arena: arena)
            }
            var shape = unsafe material_shape(
                surfaces: arena.copy(records), surface_count: records.count, form: .plane, cells: cells, origin: origin, size: size, thickness: thickness, rounding: rounding,
                center: packed_float3(center), turn: turn, positions: nil, mesh: nil, points: nil, point_count: 0, segments: nil, segment_count: 0, contents: contents, fiber: .init(), object: object,
                cut: cut)
            switch form {
            case .plane: ()
            case .sphere: unsafe shape.form = .sphere
            case .cube: unsafe shape.form = .cube
            case .positions(let positions):
                unsafe shape.form = .positions
                unsafe shape.positions = try library.unretained(positions)
            case .mesh(let mesh):
                unsafe shape.form = .mesh
                unsafe shape.mesh = arena.stored(mesh.record(in: arena))
            case .strands(let strands):
                unsafe shape.form = .strands
                unsafe shape.points = arena.buffer(strands.points)
                unsafe shape.point_count = strands.points.count
                unsafe shape.segments = arena.buffer(strands.segments)
                unsafe shape.segment_count = strands.segments.count
                unsafe shape.fiber = strands.fiber
            }
            return unsafe shape
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Picture: Sendable {
        public var radiance: any MTLTexture
        public var reflected: (any MTLTexture)?
        public var normals: (any MTLTexture)?
        public var diffuse: (any MTLTexture)?
        public var specular: (any MTLTexture)?
        public var depths: (any MTLTexture)?
        public var motions: (any MTLTexture)?
        public var roughness: (any MTLTexture)?
        public var reflections: (any MTLTexture)?
        public var changes: (any MTLTexture)?
        public var identities: (any MTLTexture)?
        public var follows: (any MTLTexture)?
        public var cleaned: (picture: any MTLTexture, denoiser: Denoiser)?

        @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_picture {
            try unsafe material_picture(
                radiance: library.unretained(radiance), reflected: reflected.map(library.unretained), normals: normals.map(library.unretained), diffuse: diffuse.map(library.unretained),
                specular: specular.map(library.unretained), depths: depths.map(library.unretained), motions: motions.map(library.unretained), roughness: roughness.map(library.unretained),
                reflections: reflections.map(library.unretained), changes: changes.map(library.unretained), identities: identities.map(library.unretained), follows: follows.map(library.unretained))
        }
    }

    let library: MaterialLibrary
    private let handle: material_scene

    @concurrent public init(_ shapes: [Shape], in owner: MaterialLibrary? = nil) async throws(RenderingError) {
        let library =
            switch owner ?? shapes.lazy.compactMap(\.library).first {
            case let library?: library
            case nil: throw RenderingError.unmet(.requiredInput)
            }
        let arena = RecordArena()
        defer { withExtendedLifetime((library, arena, shapes)) {} }
        let records = try unsafe arena.lowered(shapes, in: library)
        self.library = library
        unsafe handle = try await AtomicCell.stopping { signal throws(RenderingError) in
            try unsafe library.runtime.made { scene, error in unsafe library.runtime.scene_create(library.handle, records.first, records.count, signal, scene, error) }
        }
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.scene_destroy(handle) } }

    @concurrent public func edit(_ shapes: [Shape]) async throws(RenderingError) {
        let arena = RecordArena()
        defer { withExtendedLifetime((self, arena, shapes)) {} }
        let records = try unsafe arena.lowered(shapes, in: library)
        try await AtomicCell.stopping { signal throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.scene_edit(handle, records.first, records.count, signal, error) }
        }
    }

    public var bounds: BoundingBox {
        withExtendedLifetime(self) {
            let bounds = unsafe library.runtime.scene_bounds_read(handle)
            return BoundingBox(
                minimum: SIMD3(Double(bounds.least.x), Double(bounds.least.y), Double(bounds.least.z)), maximum: SIMD3(Double(bounds.most.x), Double(bounds.most.y), Double(bounds.most.z)))
        }
    }

    public func shot(_ view: material_view, aspect: Float = 1) -> material_shot { withExtendedLifetime(self) { unsafe library.runtime.scene_shot_read(handle, view, aspect) } }

    public func samples(in radiance: any MTLTexture) -> UInt32 {
        withExtendedLifetime((self, radiance)) { unsafe library.runtime.scene_samples_read(handle, radiance) }
    }

    @concurrent public func render(_ shots: [material_shot], by studio: Studio? = nil, into picture: Picture, pace: scheduling_pace = scheduling_pace()) async throws(RenderingError) {
        try await draw(shots, by: studio, into: picture, pace: pace)
        switch picture.cleaned {
        case let cleaned?:
            let (albedo, normal) = try (surfacePlane(as: picture.radiance), surfacePlane(as: picture.radiance))
            let seen = shots.map { stated in
                var shot = stated
                (shot.sampling.method, shot.sampling.samples) = (.surfaces, 32)
                return shot
            }
            try await draw(seen, by: studio, into: Picture(radiance: albedo, reflected: normal), pace: pace)
            let guides = Denoiser.Guides(albedo: albedo, normal: normal, state: .clean)
            try await cleaned.denoiser.denoise(Denoiser.Request(picture.radiance, into: cleaned.picture, subject: .beauty(guides: guides), quality: .high))
        case nil: break
        }
    }

    private func surfacePlane(as picture: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: picture.width, height: picture.height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let alignment = library.device.minimumLinearTextureAlignment(for: descriptor.pixelFormat)
        let row = (picture.width * MemoryLayout<SIMD4<Float16>>.stride + alignment - 1) / alignment * alignment
        switch try library.device.buffer(of: UInt8.self, count: row * picture.height).makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: row) {
        case let texture?: return texture
        case nil: throw .unavailable(.texture(width: picture.width, height: picture.height))
        }
    }

    private func draw(_ shots: [material_shot], by studio: Studio?, into picture: Picture, pace: scheduling_pace) async throws(RenderingError) {
        try studio?.library.require(library)
        defer { withExtendedLifetime((self, studio, picture)) {} }
        let record = try unsafe picture.record(in: library)
        try await AtomicCell.stopping { signal throws(RenderingError) in
            try withUnsafePointer(to: record) { record throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.scene_render(handle, studio?.handle, shots, shots.count, record, pace, signal, error) }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension material_view: NativeRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable { public static var storage: RecordStorage<Self> { .init() } }

extension MaterialLibrary {
    public var rigs: OrderedDictionary<String, Preset> { stages[String(describing: shading_light_rig.self)]?.presets ?? [:] }

    public var drawsScenes: Bool { withExtendedLifetime(self) { unsafe runtime.scene_supported(handle) } }
}
