public import ImagingLayout
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialProgram: Sendable {
    public struct Domain: Sendable {
        public var placement: MaterialPlacement
        public var width: Int
        public var height: Int
        public var positions: (any MTLTexture)?
        public var charts: (any MTLTexture)?
        public var across: TextureWrapMode
        public var down: TextureWrapMode
        public var overlap: Float
        public var feather: Float
        public var padding: Int

        public init(
            placement: MaterialPlacement, width: Int, height: Int, positions: (any MTLTexture)? = nil, charts: (any MTLTexture)? = nil, across: TextureWrapMode = .clamp,
            down: TextureWrapMode = .clamp, overlap: Float = 0, feather: Float = 0, padding: Int = 0
        ) {
            (self.placement, self.width, self.height, self.positions, self.charts) = (placement, width, height, positions, charts)
            (self.across, self.down, self.overlap, self.feather, self.padding) = (across, down, overlap, feather, padding)
        }

        public static func tile(spanning width: Float, texels: SIMD2<Int>) -> Self {
            Self(
                placement: MaterialPlacement(origin: PackedFloat3(), texel: width / Float(texels.x), turn: PackedQuaternion(0, 0, 0, 1)), width: texels.x, height: texels.y, across: .periodic,
                down: .periodic, overlap: width / 8)
        }

        var span: Float { placement.texel * Float(width) }

        @unsafe fileprivate var record: MaterialDomain {
            unsafe MaterialDomain(
                placement: placement, positions: positions.map { unsafe opaque($0) }, charts: charts.map { unsafe opaque($0) }, width: UInt32(width), height: UInt32(height), across: across, down: down,
                overlap: overlap, feather: feather, padding: UInt32(padding), reserved: 0)
        }
    }

    public struct Given: Sendable {
        public var relief: (any MTLTexture)?
        public var normals: (any MTLTexture)?
        public var sky: (any MTLTexture)?
        public var curvature: (any MTLTexture)?
        public var ground: (any MTLTexture)?
        public var runoff: (any MTLTexture)?
        public var regions: (any MTLTexture)?
        public var hardness: (any MTLTexture)?
        public var supply: (any MTLTexture)?

        public init(
            relief: (any MTLTexture)? = nil, normals: (any MTLTexture)? = nil, sky: (any MTLTexture)? = nil, curvature: (any MTLTexture)? = nil, ground: (any MTLTexture)? = nil,
            runoff: (any MTLTexture)? = nil, regions: (any MTLTexture)? = nil, hardness: (any MTLTexture)? = nil, supply: (any MTLTexture)? = nil
        ) {
            (self.relief, self.normals, self.sky, self.curvature, self.ground) = (relief, normals, sky, curvature, ground)
            (self.runoff, self.regions, self.hardness, self.supply) = (runoff, regions, hardness, supply)
        }

        @unsafe fileprivate var record: MaterialGiven {
            let held = { (texture: (any MTLTexture)?) in unsafe texture.map { unsafe opaque($0) } }
            return unsafe MaterialGiven(
                relief: held(relief), normals: held(normals), sky: held(sky), curvature: held(curvature), ground: held(ground), runoff: held(runoff), regions: held(regions), hardness: held(hardness),
                supply: held(supply))
        }
    }

    public struct Outline: Sendable {
        public var mask: any MTLTexture
        public var channel: UInt32
        public var level: Float
        public var joinsCorners: Bool
        public var capacity: UInt32
        public var stock: RegionStock

        public init(_ mask: any MTLTexture, channel: UInt32 = 0, level: Float = 0, joinsCorners: Bool = false, capacity: UInt32 = 0, stock: RegionStock = RegionStock()) {
            (self.mask, self.channel, self.level, self.joinsCorners, self.capacity, self.stock) = (mask, channel, level, joinsCorners, capacity, stock)
        }

        @unsafe fileprivate var record: MaterialOutline {
            unsafe MaterialOutline(mask: opaque(mask), channel: channel, level: level, diagonal: joinsCorners ? 1 : 0, capacity: capacity, stock: stock)
        }
    }

    public struct Environment: Sendable {
        public var given: Given
        public var relaxation: ReliefRelaxation?
        public var exposure: ReliefExposure?
        public var weathering: ReliefWeathering?
        public var wash: MaterialWash?
        public var grouping: MaterialGrouping?
        public var outline: Outline?
        public var finest: Float

        public init(
            given: Given = Given(), relaxation: ReliefRelaxation? = nil, exposure: ReliefExposure? = nil, weathering: ReliefWeathering? = nil, wash: MaterialWash? = nil,
            grouping: MaterialGrouping? = nil, outline: Outline? = nil, finest: Float = 0
        ) {
            (self.given, self.relaxation, self.exposure, self.weathering) = (given, relaxation, exposure, weathering)
            (self.wash, self.grouping, self.outline, self.finest) = (wash, grouping, outline, finest)
        }

        public static func measured(over domain: Domain, given: Given = Given()) -> Self { Self(given: given, exposure: ReliefExposure(), finest: domain.span / 1024) }

        @unsafe fileprivate func record(in arena: Arena) -> MaterialEnvironment {
            let passes = unsafe MaterialPasses(
                relaxation: arena.stored(relaxation), exposure: arena.stored(exposure), weathering: arena.stored(weathering), wash: arena.stored(wash), grouping: arena.stored(grouping),
                outline: arena.stored(outline.map { unsafe $0.record }), finest: finest, reserved: 0)
            return unsafe MaterialEnvironment(given: given.record, passes: passes)
        }
    }

    public struct Plane: Sendable {
        public var texture: any MTLTexture
        public var property: MaterialProperty
        public var range: ClosedRange<Float>

        public init(_ property: MaterialProperty, into texture: any MTLTexture, range: ClosedRange<Float> = 0...0) { (self.property, self.texture, self.range) = (property, texture, range) }
    }

    let library: MaterialLibrary
    let address: UInt
    private let images: [any MTLTexture]
    private let design: MaterialDesign?
    private let isWeathered: Bool

    // --- [PROGRAMS]

    public convenience init(_ material: Material, in library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        let graph = try unsafe material.graph(in: library, arena: arena)
        try unsafe self.init(graph, in: library, holding: material.images, of: nil)
        withExtendedLifetime(arena) {}
    }

    public convenience init(_ design: MaterialDesign) throws(RenderingError) {
        try unsafe self.init(design.library.runtime.graph(OpaquePointer(bitPattern: design.address)), in: design.library, holding: [], of: design)
    }

    @unsafe private init(_ graph: UnsafePointer<MaterialGraph>, in library: MaterialLibrary, holding images: [any MTLTexture], of design: MaterialDesign?) throws(RenderingError) {
        let stated = unsafe graph.pointee
        address = try unsafe library.runtime.made { program, error in unsafe library.runtime.create(OpaquePointer(bitPattern: library.address), graph, program, error) }
        self.library = library
        (self.images, self.design) = (images, design)
        isWeathered = unsafe stated.formed > 0 && stated.formed < stated.count
    }

    deinit { unsafe library.runtime.discard(OpaquePointer(bitPattern: address)) }

    // --- [BAKING]

    @concurrent public func bake(
        _ planes: [Plane], over domain: Domain, rows: (any MTLTexture)? = nil, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) {
        let arena = Arena()
        let bake = unsafe record(of: planes, over: domain, rows: rows, environment: environment, pace: pace, in: arena)
        try unsafe library.runtime.settled { error in unsafe library.runtime.bake(OpaquePointer(bitPattern: address), bake, error) }
        withExtendedLifetime((arena, planes, domain, rows, environment)) {}
    }

    public func encode(
        _ planes: [Plane], over domain: Domain, rows: (any MTLTexture)? = nil, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared,
        into encoder: any MTLComputeCommandEncoder
    ) throws(RenderingError) {
        let arena = Arena()
        let bake = unsafe record(of: planes, over: domain, rows: rows, environment: environment, pace: pace, in: arena)
        try unsafe library.runtime.settled { error in
            unsafe library.runtime.encode(OpaquePointer(bitPattern: address), Unmanaged.passUnretained(encoder as AnyObject).toOpaque(), bake, error)
        }
        withExtendedLifetime((arena, planes, domain, rows, environment)) {}
    }

    @concurrent public func baked(over domain: Domain, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared) async throws(RenderingError) -> BakedMaterial {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = .rgba32Float
        (descriptor.width, descriptor.height, descriptor.arrayLength) = (domain.width, domain.height, Int(material_texel_rows))
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let rows = try library.device.texture(descriptor)
        try await bake([], over: domain, rows: rows, environment: environment, pace: pace)
        return BakedMaterial(rows: rows, texel: domain.placement.texel)
    }

    @concurrent public func sample(_ property: MaterialProperty, at points: [SIMD3<Float>], footprint: Float) async throws(RenderingError) -> [SIMD4<Float>] {
        let places = points.map { point in PackedFloat3(x: point.x, y: point.y, z: point.z) }
        var values = [SIMD4<Float>](repeating: .zero, count: points.count)
        try values.withUnsafeMutableBufferPointer { values throws(RenderingError) in
            try unsafe library.runtime.settled { error in
                switch values.baseAddress {
                case let first?: unsafe library.runtime.sample(OpaquePointer(bitPattern: address), places, places.count, footprint, property, first, error)
                case nil: .done
                }
            }
        }
        return values
    }

    @unsafe private func record(of planes: [Plane], over domain: Domain, rows: (any MTLTexture)?, environment: Environment?, pace: scheduling_pace, in arena: Arena) -> UnsafePointer<MaterialBake> {
        let stored = unsafe planes.map { plane in
            unsafe MaterialPlane(texture: opaque(plane.texture), property: plane.property, least: plane.range.lowerBound, most: plane.range.upperBound, reserved: 0)
        }
        let surroundings = environment ?? (isWeathered ? .measured(over: domain) : Environment())
        return unsafe arena.copy(
            CollectionOfOne(
                MaterialBake(
                    domain: domain.record, environment: surroundings.record(in: arena), planes: arena.copy(stored), planeCount: stored.count, rows: rows.map { unsafe opaque($0) },
                    rowMask: rows.map(BakedMaterial.rowMask) ?? 0, pace: pace)))
    }
}

public struct BakedMaterial: Sendable {
    public let rows: any MTLTexture
    public let texel: Float

    public init(rows: any MTLTexture, texel: Float) { (self.rows, self.texel) = (rows, texel) }

    var extent: SIMD2<Float> { SIMD2(Float(rows.width), Float(rows.height)) * texel }

    static func rowMask(of texture: any MTLTexture) -> UInt32 { (1 << UInt32(texture.arrayLength)) - 1 }
}
