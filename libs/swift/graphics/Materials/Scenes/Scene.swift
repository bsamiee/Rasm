internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Denoising
internal import Encoding
public import MaterialsLayout
internal import MemberwiseInit
public import Meshes
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import SchedulingLayout
public import ShadingLayout
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialSurface: Sendable {
    case uniform(material_texel)
    case baked(MaterialMaps)
    case program(MaterialProgram, extent: SIMD2<Float> = .zero, corner: SIMD2<Float> = .zero, texels: Int = 0, environment: MaterialProgram.Environment? = nil, instance: MaterialBake.Instance? = nil)

    var source: MaterialProgram? {
        switch self {
        case .uniform, .baked: nil
        case .program(let program, _, _, _, _, _): program
        }
    }

    func formed(at texels: Int) -> Self {
        switch self {
        case .uniform, .baked: self
        case .program(let program, let extent, let corner, _, let environment, let instance):
            .program(program, extent: extent, corner: corner, texels: texels, environment: environment, instance: instance)
        }
    }

    @unsafe fileprivate func record(in library: MaterialLibrary, identity: UInt32, depth: UnsafePointer<Float>, arena: RecordArena) throws(RenderingError) -> material_surface {
        var surface = unsafe material_surface()
        unsafe (surface.identity, surface.depth) = (identity, depth)
        switch self {
        case .uniform(let texel): unsafe surface.texel = texel
        case .baked(let maps):
            unsafe (surface.texel, surface.row_mask, surface.extent) = (maps.uniform, maps.rowMask, maps.extent)
            unsafe surface.rows = try maps.rows.map(library.unretained)
        case .program(let program, let extent, let corner, let texels, let environment, let instance):
            try library.require(program.library)
            unsafe (surface.program, surface.extent, surface.corner) = (program.handle, extent, corner)
            unsafe surface.texels = try RenderingError.require(UInt32(exactly: texels), or: .unmet(.parameters))
            unsafe surface.environment = try arena.lowered(environment, in: library)
            unsafe surface.instance = try arena.lowered(instance, in: library)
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

@safe public final class MaterialScene: Sendable {
    @MemberwiseInit(.public) public struct Strands: Sendable {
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

        @unsafe func record(in arena: RecordArena) throws(RenderingError) -> mesh_body {
            var body = unsafe lent?() ?? stated(in: arena)
            let most = Int.max / MemoryLayout<packed_float3>.stride
            try unsafe RenderingError.require(body.positions != nil && body.triangles != nil, .requiredInput)
            try unsafe RenderingError.require((1...most).contains(body.vertex_count) && (1...(Int(UInt32.max) / 3)).contains(body.triangle_count), .parameters)
            unsafe body.frame = arena.stored(frame) ?? body.frame
            try unsafe body.frame.map { pointer throws(RenderingError) in
                let frame = unsafe pointer.pointee
                try RenderingError.require(frame.axes.determinant.isNormal && SIMD3(frame.origin).isFinite, .parameters)
            }
            let (corners, faces) = unsafe (3 * body.triangle_count, body.triangle_count)
            let (perCorner, perFace) = ([normals?.count, coordinates?.count].compactMap(\.self), [slots?.count, parts?.count].compactMap(\.self))
            let isCounted = triangles.count == corners && perCorner.allSatisfy { count in count == corners } && perFace.allSatisfy { count in count == faces }
            try unsafe RenderingError.require(lent != nil || isCounted && triangles.allSatisfy { vertex in Int(vertex) < positions.count }, .parameters)
            return unsafe body
        }

        @unsafe private func stated(in arena: RecordArena) -> mesh_body {
            unsafe mesh_body(
                positions: arena.buffer(positions), vertex_count: positions.count, triangles: arena.buffer(triangles), triangle_count: triangles.count / 3, normals: normals.flatMap(arena.buffer),
                coordinates: coordinates.flatMap(arena.buffer), slots: slots.flatMap(arena.buffer), parts: parts.flatMap(arena.buffer), frame: nil)
        }
    }

    @MemberwiseInit(.public) public struct Shape: @unsafe LibraryRecord, Sendable {
        public enum Form: Sendable {
            case plane
            case sphere
            case cube
            case positions(any MTLTexture)
            case mesh(Mesh)
            case strands(Strands)
        }

        @Init(label: "_") public var surfaces: [MaterialSurface]
        @Init(label: "as") public var form: Form
        public var identities: [UInt32] = []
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

        public init(_ surface: MaterialSurface, as form: Form) { self.init([surface], as: form) }

        func formed(at texels: Int) -> Self {
            var shape = self
            shape.surfaces = surfaces.map { surface in surface.formed(at: texels) }
            return shape
        }

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_shape {
            let relief = unsafe arena.value(depth)
            let records = try unsafe surfaces.enumerated().map { entry throws(RenderingError) in
                try unsafe entry.element.record(in: library, identity: identities.dropFirst(entry.offset).first ?? 0, depth: relief, arena: arena)
            }
            @unsafe func shape(
                _ form: material_form, positions: Unmanaged<any MTLTexture>? = nil, mesh: UnsafePointer<mesh_body>? = nil, strands: Strands = Strands([], segments: [])
            ) throws(RenderingError) -> material_shape {
                try RenderingError.require(strands.segments.allSatisfy { first in Int(first) + 4 <= strands.points.count }, .parameters)
                return unsafe material_shape(
                    surfaces: arena.copy(records), surface_count: records.count, form: form, cells: cells, origin: origin, size: size, thickness: thickness, rounding: rounding,
                    center: packed_float3(center), turn: turn, positions: positions, mesh: mesh, points: arena.buffer(strands.points), point_count: strands.points.count,
                    segments: arena.buffer(strands.segments), segment_count: strands.segments.count, contents: contents, fiber: strands.fiber, object: object, cut: cut)
            }
            return switch form {
            case .plane: try unsafe shape(.plane)
            case .sphere: try unsafe shape(.sphere)
            case .cube: try unsafe shape(.cube)
            case .positions(let texture): try unsafe shape(.positions, positions: library.unretained(texture))
            case .mesh(let mesh): try unsafe shape(.mesh, mesh: arena.value(mesh.record(in: arena)))
            case .strands(let strands): try unsafe shape(.strands, strands: strands)
            }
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

        private var planes: [any MTLTexture] { [radiance, reflected, normals, diffuse, specular, depths, motions, roughness, reflections, changes, identities, follows].compactMap(\.self) }

        @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_picture {
            try unsafe material_picture(
                radiance: library.unretained(radiance), reflected: reflected.map(library.unretained), normals: normals.map(library.unretained), diffuse: diffuse.map(library.unretained),
                specular: specular.map(library.unretained), depths: depths.map(library.unretained), motions: motions.map(library.unretained), roughness: roughness.map(library.unretained),
                reflections: reflections.map(library.unretained), changes: changes.map(library.unretained), identities: identities.map(library.unretained), follows: follows.map(library.unretained))
        }

        fileprivate func cleaning(
            on device: any MTLDevice, quality: denoising_quality, memory: UInt64?, reusing saved: () -> Picture?
        ) throws(RenderingError) -> (guides: Picture, denoise: @Sendable () async throws(RenderingError) -> Void)? {
            try cleaned.map { cleaned throws(RenderingError) in
                try RenderingError.require(cleaned.denoiser.queue.device === device, .sameDevice)
                try RenderingError.requireMatchingExtent([radiance], cleaned.picture)
                try RenderingError.requireDisjoint(planes, from: cleaned.picture)
                let guides =
                    switch saved() {
                    case let previous? where previous.radiance.extent == radiance.extent: previous
                    default: try Picture(radiance: device.linearPlane(as: radiance), reflected: device.linearPlane(as: radiance))
                    }
                let subject = Denoiser.Subject.beauty(guides: Denoiser.Guides(albedo: guides.radiance, normal: guides.reflected, state: .clean))
                let request = Denoiser.Request(radiance, into: cleaned.picture, subject: subject, quality: quality, memory: memory)
                return (guides, { () async throws(RenderingError) in try await cleaned.denoiser.denoise(request) })
            }
        }
    }

    let library: MaterialLibrary
    private let handle: material_scene
    private let turns = AsyncLock()
    private let guides = Mutex<Picture?>(nil)

    @concurrent public init(_ shapes: [Shape], in owner: MaterialLibrary? = nil) async throws(RenderingError) {
        let library = try RenderingError.require(owner ?? shapes.lazy.flatMap(\.surfaces).firstNonNil(\.source)?.library, or: .unmet(.requiredInput))
        _ = try library.requiredDevice
        self.library = library
        unsafe handle = try await Self.lending(shapes, in: library) { first, count, signal throws(RenderingError) in
            try unsafe library.runtime.made { scene, error in unsafe library.runtime.scene_create(library.handle, first, count, signal, scene, error) }
        }
    }

    deinit {
        unsafe library.runtime.scene_destroy(handle)
        extendLifetime(library)
    }

    public var bounds: BoundingBox {
        let bounds = unsafe library.runtime.scene_bounds_read(handle)
        extendLifetime(self)
        return BoundingBox(minimum: SIMD3<Double>(SIMD3(bounds.least)), maximum: SIMD3<Double>(SIMD3(bounds.most)))
    }

    @concurrent public func edit(_ shapes: [Shape]) async throws(RenderingError) {
        try await turns.withLock { () async throws(RenderingError) in
            try await Self.lending(shapes, in: library) { first, count, signal throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.scene_edit(handle, first, count, signal, error) }
            }
        }
    }

    public func shot(_ view: material_view, aspect: Float = 1) -> material_shot { withExtendedLifetime(self) { unsafe library.runtime.scene_shot_read(handle, view, aspect) } }
    public func samples(in radiance: any MTLTexture) throws(RenderingError) -> UInt32 {
        try RenderingError.require(radiance.device === library.device, .sameDevice)
        return withExtendedLifetime(self) { unsafe library.runtime.scene_samples_read(handle, radiance) }
    }

    @concurrent public func render(
        _ shots: [material_shot], by studio: Studio? = nil, into picture: Picture, pace: scheduling_pace = scheduling_pace(), guideSamples: UInt32 = 32, quality: denoising_quality = .high,
        memory: UInt64? = nil
    ) async throws(RenderingError) {
        let cleaning = try picture.cleaning(on: library.requiredDevice, quality: quality, memory: memory) { guides.withLock { held in exchange(&held, with: nil) } }
        let guidance: [(shots: [material_shot], picture: Picture)] =
            cleaning.map { cleaning in
                let guides = shots.map { original in
                    var shot = original
                    (shot.sampling.method, shot.sampling.samples, shot.restarts) = (.surfaces, guideSamples, 1)
                    return shot
                }
                return [(shots: guides, picture: cleaning.guides)]
            } ?? []
        let drawings = [(shots: shots, picture: picture)] + guidance
        try await withLighting(studio) { () async throws(RenderingError) in
            try await drawings.async.forEach { drawing async throws(RenderingError) in try await draw(drawing.shots, by: studio, into: drawing.picture, pace: pace) }
        }
        try await cleaning?.denoise()
        cleaning.map { completed in extendLifetime(guides.withLock { held in exchange(&held, with: completed.guides) }) }
    }

    func withLighting<Value>(_ studio: Studio?, _ body: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try studio?.library.require(library)
        return try await turns.withLock { () async throws(RenderingError) in
            switch studio {
            case let studio?: try await studio.turns.withLock(body)
            case nil: try await body()
            }
        }
    }

    func draw(
        _ shots: [material_shot], by studio: Studio?, into picture: Picture, pace: scheduling_pace, until cancelled: AtomicCell<UInt32> = .init(0), settled: (scheduling_status) -> Void = { _ in }
    ) async throws(RenderingError) {
        try await AtomicCell.stopping(signal: cancelled) { signal throws(RenderingError) in
            defer { extendLifetime((self, studio, picture)) }
            let record = try unsafe picture.record(in: library)
            try withUnsafePointer(to: record) { record throws(RenderingError) in
                try unsafe library.runtime.settled { error in
                    let status = unsafe library.runtime.scene_render(handle, studio?.handle, shots, shots.count, record, pace, signal, error)
                    settled(status)
                    return status
                }
            }
        }
    }

    @safe private static func lending<Value>(
        _ shapes: [Shape], in library: MaterialLibrary, _ body: (UnsafePointer<material_shape>, Int, UnsafePointer<UInt32>) throws(RenderingError) -> Value
    ) async throws(RenderingError) -> Value {
        try await AtomicCell.stopping { signal throws(RenderingError) in
            try RecordArena.with { arena throws(RenderingError) in
                defer { extendLifetime(shapes) }
                let records = try unsafe arena.lowered(shapes, in: library)
                try RenderingError.checkCancellation()
                return try unsafe body(records.first, records.count, signal)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary { public var drawsScenes: Bool { withExtendedLifetime(self) { unsafe runtime.scene_supported(handle) } } }

extension mesh_frame { var axes: simd_float3x3 { simd_float3x3(SIMD3(x), SIMD3(y), SIMD3(z)) } }

extension MTLDevice {
    fileprivate func linearPlane(as picture: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.plane(.rgba16Float, over: picture.extent)
        let row = RecordArena.aligned(picture.width * MemoryLayout<SIMD4<Float16>>.stride, alignment: minimumLinearTextureAlignment(for: descriptor.pixelFormat))
        let plane = try buffer(of: UInt8.self, count: row * picture.height).makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: row)
        return try RenderingError.require(plane, or: .unavailable(.texture(width: picture.width, height: picture.height)))
    }
}
