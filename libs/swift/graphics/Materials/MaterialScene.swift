internal import Concurrency
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialSurface: Sendable {
    case uniform(MaterialTexel, extent: SIMD2<Float>)
    case baked(BakedMaterial)
    case program(MaterialProgram, extent: SIMD2<Float>, corner: SIMD2<Float> = .zero, texels: Int = Int(MaterialSheet.quick.texels))

    @unsafe fileprivate var record: MaterialMaps {
        switch self {
        case .uniform(let texel, let extent): unsafe MaterialMaps(uniformTexel: texel, rows: nil, rowMask: 0, extent: extent, program: nil, corner: .zero, texels: 0)
        case .baked(let maps):
            unsafe MaterialMaps(
                uniformTexel: material_texel_unformed(), rows: opaque(maps.rows), rowMask: maps.rowMask, extent: maps.extent, program: nil, corner: .zero, texels: 0)
        case .program(let program, let extent, let corner, let texels):
            unsafe MaterialMaps(
                uniformTexel: material_texel_unformed(), rows: nil, rowMask: 0, extent: extent, program: program.handle.raw, corner: corner, texels: UInt32(clamping: texels))
        }
    }
}

// --- [LIGHTING]

@safe public final class Studio: Sendable {
    @MemberwiseInit(.public) public struct Light: Sendable {
        @Init(label: "_") public var record: LightRecord
        public var picture: (any MTLTexture)? = nil
        public var profile: (any MTLTexture)? = nil
        public var mask: (any MTLTexture)? = nil
    }

    @MemberwiseInit(.public) public struct Surroundings: Sendable {
        public var backdrop: StudioLight = .photographic
        public var panorama: (any MTLTexture)? = nil
        public var turn: PackedQuaternion = PackedQuaternion(0, 0, 0, 1)
        public var gain: SIMD3<Float> = .one
        public var size: Float = 1
        public var side: UInt32 = 512
        public var filteredSide: UInt32 = 128
    }

    private let library: MaterialLibrary
    fileprivate let handle: MaterialHandle

    public init(_ lights: [Light], in surroundings: Surroundings = Surroundings(), library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((arena, lights, surroundings)) {} }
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
        handle = try unsafe MaterialHandle(library.runtime.made { studio, error throws(RenderingError) in
            try unsafe library.runtime.studioCreate(library.handle.pointer, arena.stored(lighting), studio, error)
        })
    }

    public init(photographicIn library: MaterialLibrary) throws(RenderingError) {
        self.library = library
        handle = try unsafe MaterialHandle(library.runtime.made { studio, error throws(RenderingError) in
            try unsafe library.runtime.studioCreate(library.handle.pointer, nil, studio, error)
        })
    }

    deinit { unsafe library.runtime.studioDestroy(handle.raw) }
}

// --- [BODIES]

@safe public final class MaterialScene: Sendable {
    @MemberwiseInit(.public) public struct Shape: Sendable {
        @Init(label: "_") public var surface: MaterialSurface
        @Init(label: "as") public var relief: MaterialRelief
        public var positions: (any MTLTexture)? = nil
    }

    @MemberwiseInit(.public) public struct Strands: Sendable {
        @Init(label: "_") public var surface: MaterialSurface
        public var points: any MTLBuffer
        public var segments: any MTLBuffer
        public var fiber: Fiber = .hair
    }

    @MemberwiseInit(.public) public struct Guides: Sendable {
        public var normals: any MTLTexture
        public var diffuse: any MTLTexture
        public var specular: any MTLTexture
        public var depths: any MTLTexture
        public var motions: any MTLTexture
        public var roughness: any MTLTexture
    }

    private let library: MaterialLibrary
    private let handle: MaterialHandle

    public init(_ shapes: [Shape], strands: [Strands] = [], in library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((arena, shapes, strands)) {} }
        let surfaces = unsafe shapes.map { shape in unsafe MaterialShape(maps: shape.surface.record, relief: shape.relief, positions: shape.positions.map { unsafe opaque($0) }) }
        let fibers = unsafe strands.map { strand in
            unsafe MaterialStrandSet(
                maps: strand.surface.record, points: opaque(strand.points), pointCount: strand.points.length / MemoryLayout<MaterialStrandPoint>.stride, segments: opaque(strand.segments),
                segmentCount: strand.segments.length / MemoryLayout<UInt32>.stride, fiber: strand.fiber)
        }
        let body = unsafe MaterialBody(shapes: surfaces.isEmpty ? nil : arena.copy(surfaces), shapeCount: surfaces.count, strands: fibers.isEmpty ? nil : arena.copy(fibers), strandCount: fibers.count)
        self.library = library
        handle = try unsafe MaterialHandle(library.runtime.made { scene, error throws(RenderingError) in
            try unsafe library.runtime.sceneCreate(library.handle.pointer, arena.copy(CollectionOfOne(body)), scene, error)
        })
    }

    deinit { unsafe library.runtime.sceneDestroy(handle.raw) }

    public var showsDirectly: Bool { unsafe library.runtime.sceneShowSupports(Unmanaged.passUnretained(library.device as AnyObject).toOpaque()) }

    @concurrent public func light(
        _ shot: MaterialShot = .quick, by studio: Studio, into radiance: any MTLTexture, guides: Guides? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        defer { withExtendedLifetime((self, radiance, guides, studio)) {} }
        let picture = unsafe MaterialPicture(
            radiance: opaque(radiance), normals: guides.map { unsafe opaque($0.normals) }, diffuse: guides.map { unsafe opaque($0.diffuse) }, specular: guides.map { unsafe opaque($0.specular) },
            depths: guides.map { unsafe opaque($0.depths) }, motions: guides.map { unsafe opaque($0.motions) }, roughness: guides.map { unsafe opaque($0.roughness) })
        try withUnsafePointer(to: shot) { shot throws(RenderingError) in
            try withUnsafePointer(to: picture) { picture throws(RenderingError) in
                try unsafe library.runtime.settled { error throws(RenderingError) in try unsafe library.runtime.sceneLight(handle.pointer, studio.handle.pointer, shot, picture, pace, error) }
            }
        }
    }

    @concurrent public func show(
        _ shot: MaterialShot = .quick, by studio: Studio, on output: any MTLTexture, scale: Float = 1, pace: scheduling_pace = scheduling_pace_frame
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        defer { withExtendedLifetime((self, studio, output)) {} }
        try withUnsafePointer(to: shot) { shot throws(RenderingError) in
            try unsafe library.runtime.settled { error throws(RenderingError) in
                try unsafe library.runtime.sceneShow(handle.pointer, studio.handle.pointer, shot, opaque(output), scale, pace, error)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        @Init(label: "_") public var program: MaterialProgram
        public var center: SIMD3<Float> = .zero
        public var turn: PackedQuaternion = PackedQuaternion(0, 0, 0, 1)
    }

    public func camera(from eye: SIMD3<Float>, toward target: SIMD3<Float>, isPerspective: Bool = true, reach: Float, aspect: Float = 1) -> MaterialCamera {
        runtime.cameraAim(PackedFloat3(x: eye.x, y: eye.y, z: eye.z), PackedFloat3(x: target.x, y: target.y, z: target.z), isPerspective ? 1 : 0, reach, aspect)
    }

    @concurrent public func show(
        _ surface: MaterialSurface, by studio: Studio, _ shot: MaterialShot = .quick, on output: any MTLTexture, pace: scheduling_pace = scheduling_pace_frame
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        defer { withExtendedLifetime((self, surface, studio, output)) {} }
        let maps = unsafe surface.record
        try withUnsafePointer(to: maps) { maps throws(RenderingError) in
            try withUnsafePointer(to: shot) { shot throws(RenderingError) in
                try unsafe runtime.settled { error throws(RenderingError) in try unsafe runtime.mapsShow(handle.pointer, maps, studio.handle.pointer, shot, opaque(output), pace, error) }
            }
        }
    }

    @concurrent public func preview(_ layers: [Layer], on sheet: MaterialSheet = .quick, by studio: Studio? = nil, pixels: Int? = nil) async throws(RenderingError) -> any MTLTexture {
        try RenderingError.checkCancellation()
        try RenderingError.require(!layers.isEmpty && !sheet.views.isEmpty, .requiredInput)
        let side = pixels ?? Int(sheet.texels)
        let columns = sheet.views.rawValue.nonzeroBitCount
        let limit = device.maximumTexture2DExtent / columns
        try RenderingError.require(side > 0 && side <= limit, .capacity(side, limit: limit))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: side * columns, height: side, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let picture = try device.texture(descriptor)
        defer { withExtendedLifetime((self, layers, studio, picture)) {} }
        let records = try unsafe layers.map { layer throws(RenderingError) in
            try unsafe MaterialSheetLayer(program: layer.program.handle.pointer, center: PackedFloat3(x: layer.center.x, y: layer.center.y, z: layer.center.z), turn: layer.turn)
        }
        try withUnsafePointer(to: sheet) { sheet throws(RenderingError) in
            try unsafe runtime.settled { error in
                unsafe runtime.sheetPreview(records, records.count, sheet, studio?.handle.raw, opaque(picture), error)
            }
        }
        return picture
    }
}

extension MaterialProgram {
    @concurrent public func preview(_ sheet: MaterialSheet = .quick, by studio: Studio? = nil, pixels: Int? = nil) async throws(RenderingError) -> any MTLTexture {
        try await library.preview([MaterialLibrary.Layer(self)], on: sheet, by: studio, pixels: pixels)
    }
}
