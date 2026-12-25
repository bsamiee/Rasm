public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialSurface: Sendable {
    case uniform(MaterialTexel, extent: SIMD2<Float>)
    case baked(BakedMaterial)
    case program(MaterialProgram, extent: SIMD2<Float>, corner: SIMD2<Float> = .zero, texels: Int = 1024)

    @unsafe fileprivate var record: MaterialMaps {
        switch self {
        case .uniform(let texel, let extent): unsafe MaterialMaps(uniformTexel: texel, rows: nil, rowMask: 0, extent: extent, program: nil, corner: .zero, texels: 0)
        case .baked(let maps):
            unsafe MaterialMaps(
                uniformTexel: material_texel_unformed(), rows: opaque(maps.rows), rowMask: BakedMaterial.rowMask(of: maps.rows), extent: maps.extent, program: nil, corner: .zero, texels: 0)
        case .program(let program, let extent, let corner, let texels):
            unsafe MaterialMaps(
                uniformTexel: material_texel_unformed(), rows: nil, rowMask: 0, extent: extent, program: OpaquePointer(bitPattern: program.address), corner: corner, texels: UInt32(texels))
        }
    }
}

// --- [LIGHTING]

@safe public final class Studio: Sendable {
    public struct Light: Sendable {
        public var record: LightRecord
        public var picture: (any MTLTexture)?
        public var profile: (any MTLTexture)?
        public var mask: (any MTLTexture)?

        public init(_ record: LightRecord, picture: (any MTLTexture)? = nil, profile: (any MTLTexture)? = nil, mask: (any MTLTexture)? = nil) {
            (self.record, self.picture, self.profile, self.mask) = (record, picture, profile, mask)
        }
    }

    public struct Surroundings: Sendable {
        public var backdrop: StudioLight
        public var panorama: (any MTLTexture)?
        public var turn: PackedQuaternion
        public var gain: SIMD3<Float>
        public var size: Float
        public var side: UInt32
        public var filteredSide: UInt32

        public init(
            backdrop: StudioLight = .photographic, panorama: (any MTLTexture)? = nil, turn: PackedQuaternion = PackedQuaternion(0, 0, 0, 1), gain: SIMD3<Float> = .one, size: Float = 1,
            side: UInt32 = 512, filteredSide: UInt32 = 128
        ) {
            (self.backdrop, self.panorama, self.turn, self.gain) = (backdrop, panorama, turn, gain)
            (self.size, self.side, self.filteredSide) = (size, side, filteredSide)
        }
    }

    private let library: MaterialLibrary
    fileprivate let address: UInt

    public init(_ lights: [Light], in surroundings: Surroundings = Surroundings(), library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        let isTextured = lights.contains { $0.picture != nil || $0.profile != nil || $0.mask != nil }
        let textures = unsafe lights.map { light in
            unsafe MaterialLightTextures(picture: light.picture.map { unsafe opaque($0) }, profile: light.profile.map { unsafe opaque($0) }, mask: light.mask.map { unsafe opaque($0) })
        }
        let gain = PackedFloat3(x: surroundings.gain.x, y: surroundings.gain.y, z: surroundings.gain.z)
        let lighting = unsafe MaterialLighting(
            lights: lights.isEmpty ? nil : arena.copy(lights.map(\.record)), textures: isTextured ? arena.copy(textures) : nil, lightCount: lights.count,
            panorama: surroundings.panorama.map { unsafe opaque($0) }, backdrop: surroundings.backdrop, turn: surroundings.turn, gain: gain, size: surroundings.size, side: surroundings.side,
            filteredSide: surroundings.filteredSide)
        self.library = library
        address = try unsafe library.runtime.made { studio, error in unsafe library.runtime.furnish(OpaquePointer(bitPattern: library.address), arena.stored(lighting), studio, error) }
        withExtendedLifetime((arena, lights, surroundings)) {}
    }

    public init(photographicIn library: MaterialLibrary) throws(RenderingError) {
        self.library = library
        address = try unsafe library.runtime.made { studio, error in unsafe library.runtime.furnish(OpaquePointer(bitPattern: library.address), nil, studio, error) }
    }

    deinit { unsafe library.runtime.clear(OpaquePointer(bitPattern: address)) }
}

// --- [BODIES]

@safe public final class MaterialScene: Sendable {
    public struct Shape: Sendable {
        public var surface: MaterialSurface
        public var relief: MaterialRelief
        public var positions: (any MTLTexture)?

        public init(_ surface: MaterialSurface, as relief: MaterialRelief, positions: (any MTLTexture)? = nil) { (self.surface, self.relief, self.positions) = (surface, relief, positions) }
    }

    public struct Strands: Sendable {
        public var surface: MaterialSurface
        public var points: any MTLBuffer
        public var segments: any MTLBuffer
        public var fiber: Fiber

        public init(_ surface: MaterialSurface, points: any MTLBuffer, segments: any MTLBuffer, fiber: Fiber = .hair) {
            (self.surface, self.points, self.segments, self.fiber) = (surface, points, segments, fiber)
        }
    }

    public struct Guides: Sendable {
        public var normals: any MTLTexture
        public var diffuse: any MTLTexture
        public var specular: any MTLTexture
        public var depths: any MTLTexture
        public var motions: any MTLTexture
        public var roughness: any MTLTexture

        public init(
            normals: any MTLTexture, diffuse: any MTLTexture, specular: any MTLTexture, depths: any MTLTexture, motions: any MTLTexture, roughness: any MTLTexture
        ) { (self.normals, self.diffuse, self.specular, self.depths, self.motions, self.roughness) = (normals, diffuse, specular, depths, motions, roughness) }
    }

    private let library: MaterialLibrary
    private let address: UInt
    private let turn = Mutex(())

    public init(_ shapes: [Shape], strands: [Strands] = [], in library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        let surfaces = unsafe shapes.map { shape in unsafe MaterialShape(maps: shape.surface.record, relief: shape.relief, positions: shape.positions.map { unsafe opaque($0) }) }
        let fibers = unsafe strands.map { strand in
            unsafe MaterialStrandSet(
                maps: strand.surface.record, points: opaque(strand.points), pointCount: strand.points.length / MemoryLayout<MaterialStrandPoint>.stride, segments: opaque(strand.segments),
                segmentCount: strand.segments.length / MemoryLayout<UInt32>.stride, fiber: strand.fiber)
        }
        let body = unsafe MaterialBody(
            shapes: surfaces.isEmpty ? nil : arena.copy(surfaces), shapeCount: surfaces.count, strands: fibers.isEmpty ? nil : arena.copy(fibers), strandCount: fibers.count)
        self.library = library
        address = try unsafe library.runtime.made { scene, error in unsafe library.runtime.raise(OpaquePointer(bitPattern: library.address), arena.copy(CollectionOfOne(body)), scene, error) }
        withExtendedLifetime((arena, shapes, strands)) {}
    }

    deinit { unsafe library.runtime.lower(OpaquePointer(bitPattern: address)) }

    public var showsDirectly: Bool { unsafe library.runtime.shows(Unmanaged.passUnretained(library.device as AnyObject).toOpaque()) }

    @concurrent public func light(
        _ shot: MaterialShot = .quick, by studio: Studio, into radiance: any MTLTexture, guides: Guides? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) {
        let picture = unsafe MaterialPicture(
            radiance: opaque(radiance), normals: guides.map { unsafe opaque($0.normals) }, diffuse: guides.map { unsafe opaque($0.diffuse) }, specular: guides.map { unsafe opaque($0.specular) },
            depths: guides.map { unsafe opaque($0.depths) }, motions: guides.map { unsafe opaque($0.motions) }, roughness: guides.map { unsafe opaque($0.roughness) })
        try withUnsafePointer(to: shot) { shot throws(RenderingError) in
            try withUnsafePointer(to: picture) { picture throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.light(OpaquePointer(bitPattern: address), OpaquePointer(bitPattern: studio.address), shot, picture, pace, error) }
            }
        }
        withExtendedLifetime((radiance, guides, studio)) {}
    }

    @concurrent public func show(_ shot: MaterialShot = .quick, by studio: Studio, on output: any MTLTexture, scale: Float = 1, pace: scheduling_pace = scheduling_pace_frame) async throws(RenderingError) {
        try turn.withLock { _ throws(RenderingError) in
            try withUnsafePointer(to: shot) { shot throws(RenderingError) in
                try unsafe library.runtime.settled { error in
                    unsafe library.runtime.show(OpaquePointer(bitPattern: address), OpaquePointer(bitPattern: studio.address), shot, opaque(output), scale, pace, error)
                }
            }
        }
        withExtendedLifetime(studio) {}
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    public struct Layer: Sendable {
        public var program: MaterialProgram
        public var center: SIMD3<Float>
        public var turn: PackedQuaternion

        public init(_ program: MaterialProgram, center: SIMD3<Float> = .zero, turn: PackedQuaternion = PackedQuaternion(0, 0, 0, 1)) { (self.program, self.center, self.turn) = (program, center, turn) }
    }

    public func camera(from eye: SIMD3<Float>, toward target: SIMD3<Float>, isPerspective: Bool = true, reach: Float, aspect: Float = 1) -> MaterialCamera {
        unsafe runtime.aim(PackedFloat3(x: eye.x, y: eye.y, z: eye.z), PackedFloat3(x: target.x, y: target.y, z: target.z), isPerspective ? 1 : 0, reach, aspect)
    }

    @concurrent public func show(
        _ surface: MaterialSurface, by studio: Studio, _ shot: MaterialShot = .quick, on output: any MTLTexture, pace: scheduling_pace = scheduling_pace_frame
    ) async throws(RenderingError) {
        let maps = unsafe surface.record
        try withUnsafePointer(to: maps) { maps throws(RenderingError) in
            try withUnsafePointer(to: shot) { shot throws(RenderingError) in
                try unsafe runtime.settled { error in
                    unsafe runtime.spread(OpaquePointer(bitPattern: address), maps, OpaquePointer(bitPattern: studio.address), shot, opaque(output), pace, error)
                }
            }
        }
        withExtendedLifetime((surface, studio, output)) {}
    }

    @concurrent public func preview(_ layers: [Layer], on sheet: MaterialSheet = .quick, by studio: Studio? = nil, pixels: Int = 512) async throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: pixels * max(1, sheet.views.rawValue.nonzeroBitCount), height: pixels, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let picture = try device.texture(descriptor)
        let records = unsafe layers.map { layer in
            unsafe MaterialSheetLayer(
                program: OpaquePointer(bitPattern: layer.program.address), center: PackedFloat3(x: layer.center.x, y: layer.center.y, z: layer.center.z), turn: layer.turn)
        }
        try RenderingError.require(!layers.isEmpty, .requiredInput)
        try unsafe records.withUnsafeBufferPointer { records throws(RenderingError) in
            try withUnsafePointer(to: sheet) { sheet throws(RenderingError) in
                try unsafe runtime.settled { error in
                    unsafe runtime.preview(records.baseAddress!, records.count, sheet, studio.flatMap { unsafe OpaquePointer(bitPattern: $0.address) }, opaque(picture), error)
                }
            }
        }
        withExtendedLifetime((layers, studio)) {}
        return picture
    }
}

extension MaterialProgram {
    @concurrent public func preview(_ sheet: MaterialSheet = .quick, by studio: Studio? = nil, pixels: Int = 512) async throws(RenderingError) -> any MTLTexture {
        try await library.preview([MaterialLibrary.Layer(self)], on: sheet, by: studio, pixels: pixels)
    }
}
