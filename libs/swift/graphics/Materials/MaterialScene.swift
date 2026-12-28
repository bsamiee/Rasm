internal import Concurrency
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialSurface: Sendable {
    case uniform(material_texel, extent: SIMD2<Float>)
    case baked(MaterialMaps)
    case program(MaterialProgram, extent: SIMD2<Float>, corner: SIMD2<Float> = .zero, texels: Int = Int(material_sheet.quick.texels))

    fileprivate var library: MaterialLibrary? {
        switch self {
        case .uniform, .baked: nil
        case .program(let program, _, _, _): program.library
        }
    }

    @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_maps {
        switch self {
        case .uniform(let texel, let extent): return unsafe material_maps(uniform_texel: texel, rows: nil, row_mask: 0, extent: extent, program: nil, corner: .zero, texels: 0)
        case .baked(let maps):
            return try unsafe material_maps(
                uniform_texel: maps.uniform, rows: maps.rows.map(library.opaque), row_mask: .init(truncatingIfNeeded: maps.rowMask), extent: maps.extent, program: nil, corner: .zero, texels: 0)
        case .program(let program, let extent, let corner, let texels):
            try library.require(program.library)
            return unsafe material_maps(uniform_texel: material_texel_unformed(), rows: nil, row_mask: 0, extent: extent, program: program.handle, corner: corner, texels: UInt32(clamping: texels))
        }
    }
}

// --- [LIGHTING]

@safe public final class Studio: Sendable {
    @MemberwiseInit(.public) public struct Light: Sendable {
        @Init(label: "_") public var record: metal_light
        public var picture: (any MTLTexture)? = nil
        public var profile: (any MTLTexture)? = nil
        public var mask: (any MTLTexture)? = nil
    }

    @MemberwiseInit(.public) public struct Surroundings: Sendable {
        public var backdrop: metal_studio = unsafe material_lighting.photographic.backdrop
        public var panorama: (any MTLTexture)? = nil
        public var turn: metal_packed_quaternion = unsafe material_lighting.photographic.turn
        public var gain: SIMD3<Float> = {
            let gain = unsafe material_lighting.photographic.gain
            return SIMD3(gain.x, gain.y, gain.z)
        }()
        public var size: Float = unsafe material_lighting.photographic.size
        public var side: UInt32 = unsafe material_lighting.photographic.side
        public var filteredSide: UInt32 = unsafe material_lighting.photographic.filtered_side
    }

    fileprivate let library: MaterialLibrary
    fileprivate let handle: material_studio

    public init(_ lights: [Light], in surroundings: Surroundings = Surroundings(), library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((library, arena, lights, surroundings)) {} }
        let textured = lights.contains { $0.picture != nil || $0.profile != nil || $0.mask != nil } ? lights : []
        let textures = try unsafe textured.map { light throws(RenderingError) in
            try unsafe material_light_textures(picture: light.picture.map(library.opaque), profile: light.profile.map(library.opaque), mask: light.mask.map(library.opaque))
        }
        let lighting = try unsafe material_lighting(
            lights: arena.buffer(lights.lazy.map(\.record)), textures: arena.buffer(textures), light_count: lights.count, panorama: surroundings.panorama.map(library.opaque),
            backdrop: surroundings.backdrop, turn: surroundings.turn, gain: packed_float3(surroundings.gain), size: surroundings.size, side: surroundings.side, filtered_side: surroundings.filteredSide
        )
        self.library = library
        unsafe handle = try library.runtime.made { studio, error in unsafe library.runtime.studio_create(library.handle, arena.stored(lighting), studio, error) }
    }

    public init(photographicIn library: MaterialLibrary) throws(RenderingError) {
        defer { withExtendedLifetime(library) {} }
        self.library = library
        unsafe handle = try library.runtime.made { studio, error in unsafe library.runtime.studio_create(library.handle, nil, studio, error) }
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.studio_destroy(handle) } }

    @concurrent public func show(_ surface: MaterialSurface, _ shot: material_shot = .quick, on output: any MTLTexture, pace: scheduling_pace = scheduling_pace_frame) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        defer { withExtendedLifetime((self, surface, output)) {} }
        let destination = try unsafe library.opaque(output)
        let maps = try unsafe surface.record(in: library)
        try withUnsafePointer(to: maps) { maps throws(RenderingError) in
            try withUnsafePointer(to: shot) { shot throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.maps_show(library.handle, maps, handle, shot, destination, pace, error) }
            }
        }
    }
}

// --- [BODIES]

@safe public final class MaterialScene: Sendable {
    @MemberwiseInit(.public) public struct Shape: Sendable {
        @Init(label: "_") public var surface: MaterialSurface
        @Init(label: "as") public var relief: material_relief
        public var positions: (any MTLTexture)? = nil
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Strands: Sendable {
        @Init(label: "_") public var surface: MaterialSurface
        public var points: any MTLBuffer
        public var pointCount: Int?
        public var segments: any MTLBuffer
        public var segmentCount: Int?
        public var fiber: metal_fiber = .hair
    }

    @MemberwiseInit(.public) public struct Guides: Sendable {
        public var normals: any MTLTexture
        public var diffuse: any MTLTexture
        public var specular: any MTLTexture
        public var depths: any MTLTexture
        public var motions: any MTLTexture
        public var roughness: any MTLTexture
        public var reflections: any MTLTexture
    }

    private let library: MaterialLibrary
    private let handle: material_scene

    public init(_ shapes: [Shape], strands: [Strands] = [], in owner: MaterialLibrary? = nil) throws(RenderingError) {
        let library =
            switch owner ?? shapes.lazy.compactMap(\.surface.library).first ?? strands.lazy.compactMap(\.surface.library).first {
            case let library?: library
            case nil: throw RenderingError.unmet(.requiredInput)
            }
        defer { withExtendedLifetime((library, shapes, strands)) {} }
        let surfaces = try unsafe shapes.map { shape throws(RenderingError) in
            try unsafe material_shape(maps: shape.surface.record(in: library), relief: shape.relief, positions: shape.positions.map(library.opaque))
        }
        let fibers = try unsafe strands.map { strand throws(RenderingError) in
            try unsafe material_strand_set(
                maps: strand.surface.record(in: library), points: library.opaque(strand.points), point_count: strand.pointCount ?? strand.points.length / MemoryLayout<material_strand_point>.stride,
                segments: library.opaque(strand.segments), segment_count: strand.segmentCount ?? strand.segments.length / MemoryLayout<UInt32>.stride, fiber: strand.fiber)
        }
        self.library = library
        unsafe handle = try library.runtime.made { scene, error in
            surfaces.withUnsafeBufferPointer { surfaces in
                fibers.withUnsafeBufferPointer { fibers in
                    var body = unsafe material_body(shapes: surfaces.baseAddress, shape_count: surfaces.count, strands: fibers.baseAddress, strand_count: fibers.count)
                    return unsafe library.runtime.scene_create(library.handle, &body, scene, error)
                }
            }
        }
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.scene_destroy(handle) } }

    public var showsDirectly: Bool { withExtendedLifetime(library) { unsafe library.runtime.scene_show_supports(Unmanaged.passUnretained(library.device as AnyObject).toOpaque()) } }

    @concurrent public func light(
        _ shot: material_shot = .quick, by studio: Studio, into radiance: any MTLTexture, guides: Guides? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        try library.require(studio.library)
        defer { withExtendedLifetime((self, radiance, guides, studio)) {} }
        let picture = try unsafe material_picture(
            radiance: library.opaque(radiance), normals: (guides?.normals).map(library.opaque), diffuse: (guides?.diffuse).map(library.opaque), specular: (guides?.specular).map(library.opaque),
            depths: (guides?.depths).map(library.opaque), motions: (guides?.motions).map(library.opaque), roughness: (guides?.roughness).map(library.opaque), reflections: (guides?.reflections).map(library.opaque))
        try withUnsafePointer(to: shot) { shot throws(RenderingError) in
            try withUnsafePointer(to: picture) { picture throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.scene_light(handle, studio.handle, shot, picture, pace, error) }
            }
        }
    }

    @concurrent public func show(
        _ shot: material_shot = .quick, by studio: Studio, on output: any MTLTexture, scale: Float = 1, pace: scheduling_pace = scheduling_pace_frame
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        try library.require(studio.library)
        defer { withExtendedLifetime((self, studio, output)) {} }
        let destination = try unsafe library.opaque(output)
        try withUnsafePointer(to: shot) { shot throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.scene_show(handle, studio.handle, shot, destination, scale, pace, error) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        @Init(label: "_") public var program: MaterialProgram
        public var center: SIMD3<Float> = .zero
        public var turn: metal_packed_quaternion = metal_packed_quaternion(0, 0, 0, 1)
    }

    public func camera(from eye: SIMD3<Float>, toward target: SIMD3<Float>, perspective: Float = 1, reach: Float, aspect: Float = 1) -> material_camera {
        withExtendedLifetime(self) { runtime.camera_aim(packed_float3(eye), packed_float3(target), perspective, reach, aspect) }
    }

    @concurrent public static func preview(_ layers: [Layer], on sheet: material_sheet = .quick, by studio: Studio? = nil, pixels: Int? = nil) async throws(RenderingError) -> any MTLTexture {
        try RenderingError.checkCancellation()
        let library =
            switch layers.first {
            case let first? where !sheet.views.isEmpty: first.program.library
            case nil, .some: throw RenderingError.unmet(.requiredInput)
            }
        try studio?.library.require(library)
        let records = try layers.map { layer throws(RenderingError) in
            try library.require(layer.program.library)
            return unsafe material_sheet_layer(program: layer.program.handle, center: packed_float3(layer.center), turn: layer.turn)
        }
        let device = library.device
        let side = pixels ?? Int(sheet.texels)
        let columns = sheet.views.rawValue.nonzeroBitCount
        let limit = device.maximumTexture2DExtent / columns
        try RenderingError.require(side > 0 && side <= limit, .capacity(side, limit: limit))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: side * columns, height: side, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let picture = try device.texture(descriptor)
        defer { withExtendedLifetime((library, layers, studio, picture)) {} }
        let destination = try unsafe library.opaque(picture)
        try withUnsafePointer(to: sheet) { sheet throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.sheet_preview(records, records.count, sheet, studio?.handle, destination, error) }
        }
        return picture
    }
}

extension MaterialProgram {
    @concurrent public func preview(_ sheet: material_sheet = .quick, by studio: Studio? = nil, pixels: Int? = nil) async throws(RenderingError) -> any MTLTexture {
        try await MaterialLibrary.preview([.init(self)], on: sheet, by: studio, pixels: pixels)
    }
}
