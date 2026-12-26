internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import Foundation
public import ImagingLayout
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialProgram: Sendable {
    @MemberwiseInit(.public) public struct Domain: Sendable {
        public var placement: MaterialPlacement
        public var width: Int
        public var height: Int
        public var positions: (any MTLTexture)? = nil
        public var charts: (any MTLTexture)? = nil
        public var across: TextureWrapMode = .clamp
        public var down: TextureWrapMode = .clamp
        public var overlap: Float = 0
        public var feather: Float = 0
        public var padding: Int = 0
        public var first: GridOrigin = .init()
        public var reduction: UInt32 = 1

        public static func tile(spanning width: Float, texels: SIMD2<Int>) -> Self {
            let pitch = width / Float(texels.x)
            return Self(
                placement: MaterialPlacement(origin: PackedFloat3(), texel: pitch, turn: PackedQuaternion(0, 0, 0, 1)), width: texels.x, height: texels.y, across: .periodic, down: .periodic,
                overlap: pitch * Float(min(texels.x, texels.y)) / 8)
        }

        @unsafe fileprivate var record: MaterialDomain {
            unsafe MaterialDomain(
                placement: placement, positions: positions.map { unsafe opaque($0) }, charts: charts.map { unsafe opaque($0) }, width: UInt32(clamping: width), height: UInt32(clamping: height),
                across: across, down: down, overlap: overlap, feather: feather, padding: UInt32(clamping: padding), reserved: 0)
        }
    }

    @MemberwiseInit(.public) public struct Given: Sendable {
        public var relief: (any MTLTexture)? = nil
        public var normals: (any MTLTexture)? = nil
        public var sky: (any MTLTexture)? = nil
        public var curvature: (any MTLTexture)? = nil
        public var ground: (any MTLTexture)? = nil
        public var runoff: (any MTLTexture)? = nil
        public var regions: (any MTLTexture)? = nil
        public var hardness: (any MTLTexture)? = nil
        public var supply: (any MTLTexture)? = nil
        public var mesh: (any MTLTexture)? = nil

        @unsafe fileprivate var record: MaterialGiven {
            let held = { (texture: (any MTLTexture)?) in unsafe texture.map { unsafe opaque($0) } }
            return unsafe MaterialGiven(
                relief: held(relief), normals: held(normals), sky: held(sky), curvature: held(curvature), ground: held(ground), runoff: held(runoff), regions: held(regions), hardness: held(hardness),
                supply: held(supply), mesh: held(mesh))
        }
    }

    @MemberwiseInit(.public) public struct Outline: Sendable {
        @Init(label: "_") public var mask: any MTLTexture
        public var channel: UInt32 = 0
        public var level: Float = 0
        public var joinsCorners: Bool = false
        public var capacity: UInt32 = 0
        public var stock: RegionStock = RegionStock()

        @unsafe fileprivate var record: MaterialOutline { unsafe MaterialOutline(mask: opaque(mask), channel: channel, level: level, diagonal: joinsCorners ? 1 : 0, capacity: capacity, stock: stock) }
    }

    @MemberwiseInit(.public) public struct Environment: Sendable {
        public var given: Given = Given()
        public var relaxation: ReliefRelaxation? = nil
        public var exposure: ReliefExposure? = nil
        public var weathering: ReliefWeathering? = nil
        public var wash: MaterialWash? = nil
        public var grouping: MaterialGrouping? = nil
        public var outline: Outline? = nil
        public var finest: Float = 0

        public static func measured(over domain: Domain, given: Given = Given()) -> Self { Self(given: given, exposure: ReliefExposure(), finest: domain.placement.texel) }

        @unsafe fileprivate func record(in arena: Arena) -> MaterialEnvironment {
            let passes = unsafe MaterialPasses(
                relaxation: arena.stored(relaxation), exposure: arena.stored(exposure), weathering: arena.stored(weathering), wash: arena.stored(wash), grouping: arena.stored(grouping),
                outline: arena.stored(outline.map { unsafe $0.record }), finest: finest, reserved: 0)
            return unsafe MaterialEnvironment(given: given.record, passes: passes)
        }
    }

    @MemberwiseInit(.public) public struct Plane: Sendable {
        @Init(label: "_") public var property: MaterialProperty
        @Init(label: "into") public var texture: any MTLTexture
        public var range: ClosedRange<Float> = 0...0
    }

    @MemberwiseInit(.public) public struct ImageBinding: Sendable {
        @Init(label: "_") public let texture: any MTLTexture
        @Init(.public, default: nil, label: "holding") private let owner: (any Sendable)?
    }

    let library: MaterialLibrary
    let handle: MaterialHandle
    package let stages: [(stage: MaterialLibrary.Stage, preset: String?)]
    public var width: Float { stages.last { $0.stage.role == .substance }?.stage.width ?? stages.last?.stage.width ?? MaterialSheet.quick.size }
    private let isWeathered: Bool
    private let images: [ImageBinding]

    // --- [PROGRAMS]

    public convenience init(_ material: Material, in library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((arena, material)) {} }
        let graph = try unsafe material.graph(in: library, arena: arena)
        let handle = try unsafe library.runtime.made { program, error throws(RenderingError) in try unsafe library.runtime.programCreate(library.handle.pointer, graph, program, error) }
        unsafe self.init(handle, in: library, holding: [])
    }

    @concurrent public convenience init(_ design: MaterialDesign) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let sources = Set(design.images.map(Source.init))
        switch sources.first {
        case nil: try self.init(design) { _ in nil }
        case .some:
            let queue =
                switch design.library.device.makeCommandQueue() {
                case let queue?: queue
                case nil: throw RenderingError.unavailable(.commandQueue)
                }
            let context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAf.rawValue])
            let resolved = try await sources.concurrentMap { source async throws(RenderingError) in (source, try await source.binding(using: context, on: queue)) }
            try RenderingError.checkCancellation()
            let bindings = Dictionary(uniqueKeysWithValues: resolved)
            try self.init(design) { bindings[Source($0)] }
        }
    }

    public convenience init(_ design: MaterialDesign, resolving resolve: (MaterialDesign.Image) throws(RenderingError) -> ImageBinding?) throws(RenderingError) {
        let library = design.library
        let images = try design.images.map(resolve)
        defer { withExtendedLifetime((design, images)) {} }
        let textures = unsafe images.map { binding in unsafe binding.map { unsafe opaque($0.texture) } }
        let handle = try textures.withUnsafeBufferPointer { held throws(RenderingError) in
            try unsafe library.runtime.made { program, error throws(RenderingError) in
                try unsafe library.runtime.programCreateDesign(library.handle.pointer, design.handle.pointer, held.baseAddress, held.count, program, error)
            }
        }
        unsafe self.init(handle, in: library, holding: images.compactMap(\.self))
    }

    @unsafe private init(_ handle: OpaquePointer, in library: MaterialLibrary, holding images: [ImageBinding]) {
        let stated = unsafe library.runtime.programGraphRead(handle).pointee
        stages = unsafe UnsafeBufferPointer(start: stated.nodes, count: stated.count).compactMap { node in
            let stage = unsafe library.stages[String(cString: node.stage)]
            let preset = unsafe node.base.map { unsafe String(cString: $0) }
            return stage.map { ($0, preset) }
        }
        self.library = library
        self.handle = unsafe MaterialHandle(handle)
        self.images = images
        isWeathered = unsafe stated.formed > 0 && stated.formed < stated.count
    }

    deinit { unsafe library.runtime.programDestroy(handle.raw) }

    // --- [BAKING]

    @concurrent public func bake(
        _ planes: [Plane], over domain: Domain, rows: (any MTLTexture)? = nil, rowMask: UInt32? = nil, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let arena = Arena()
        defer { withExtendedLifetime((self, arena, planes, domain, rows, environment)) {} }
        let bake = unsafe record(of: planes, over: domain, rows: rows, rowMask: rowMask, environment: environment, pace: pace, in: arena)
        try unsafe library.runtime.settled { error throws(RenderingError) in try unsafe library.runtime.programBake(handle.pointer, bake, error) }
    }

    public func encode(
        _ planes: [Plane], over domain: Domain, rows: (any MTLTexture)? = nil, rowMask: UInt32? = nil, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared,
        into encoder: any MTLComputeCommandEncoder, on commands: any MTLCommandBuffer
    ) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((arena, encoder)) {} }
        let bake = unsafe record(of: planes, over: domain, rows: rows, rowMask: rowMask, environment: environment, pace: pace, in: arena)
        commands.addCompletedHandler { [self] _ in withExtendedLifetime((self, planes, domain, rows, environment)) {} }
        try unsafe library.runtime.settled { error throws(RenderingError) in
            try unsafe library.runtime.programEncode(handle.pointer, Unmanaged.passUnretained(encoder as AnyObject).toOpaque(), bake, error)
        }
    }

    @concurrent public func baked(
        over domain: Domain, rowMask: UInt32 = BakedMaterial.allRows, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) -> BakedMaterial {
        try RenderingError.require(rowMask != 0 && rowMask & ~BakedMaterial.allRows == 0, .parameters)
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = .rgba32Float
        let factor = Int(max(1, domain.reduction))
        try RenderingError.require(domain.width >= Int(domain.first.x) + factor && domain.height >= Int(domain.first.y) + factor, .parameters)
        descriptor.width = (domain.width - Int(domain.first.x)) / factor
        descriptor.height = (domain.height - Int(domain.first.y)) / factor
        descriptor.arrayLength = rowMask.nonzeroBitCount
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let rows = try library.device.texture(descriptor)
        try await bake([], over: domain, rows: rows, rowMask: rowMask, environment: environment, pace: pace)
        return BakedMaterial(rows: rows, texel: domain.placement.texel * Float(factor), rowMask: rowMask)
    }

    @concurrent public func sample(_ property: MaterialProperty, at points: [SIMD3<Float>], footprint: Float) async throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.checkCancellation()
        let places = points.map { point in PackedFloat3(x: point.x, y: point.y, z: point.z) }
        var values = [SIMD4<Float>](repeating: .zero, count: points.count)
        try values.withUnsafeMutableBufferPointer { values throws(RenderingError) in
            try unsafe library.runtime.settled { error throws(RenderingError) in
                switch values.baseAddress {
                case let first?: try unsafe library.runtime.programSample(handle.pointer, places, places.count, footprint, property, first, error)
                case nil: .done
                }
            }
        }
        return values
    }

    @unsafe private func record(
        of planes: [Plane], over domain: Domain, rows: (any MTLTexture)?, rowMask: UInt32?, environment: Environment?, pace: scheduling_pace, in arena: Arena
    ) -> UnsafePointer<MaterialBake> {
        let stored = unsafe planes.map { plane in
            unsafe MaterialPlane(texture: opaque(plane.texture), property: plane.property, least: plane.range.lowerBound, most: plane.range.upperBound, reserved: 0)
        }
        let surroundings = environment ?? (isWeathered ? .measured(over: domain) : Environment())
        return unsafe arena.copy(
            CollectionOfOne(
                MaterialBake(
                    domain: domain.record, environment: surroundings.record(in: arena), planes: arena.copy(stored), planeCount: stored.count, rows: rows.map { unsafe opaque($0) },
                    rowMask: rows.map { rowMask ?? BakedMaterial.prefixMask($0.arrayLength) } ?? 0, pace: pace, first: domain.first, reduction: domain.reduction)))
    }
}

extension MaterialProgram {
    private struct Source: Hashable, Sendable {
        let url: URL
        let isColor: Bool

        init(_ image: MaterialDesign.Image) { (url, isColor) = (image.url, image.isColor) }

        func binding(using context: CIContext, on queue: any MTLCommandQueue) async throws(RenderingError) -> ImageBinding {
            try RenderingError.checkCancellation()
            let options: [CIImageOption: Any] = isColor ? [.applyOrientationProperty: true] : [.applyOrientationProperty: true, .colorSpace: NSNull()]
            let image =
                switch CIImage(contentsOf: url, options: options) {
                case let image?: image
                case nil: throw RenderingError.unreadableImage(url)
                }
            let bounds = try image.extent.finitePixelExtent()
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: bounds.width, height: bounds.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .private
            let texture = try queue.device.texture(descriptor)
            try await context.render(image, to: texture, bounds: bounds.integral, on: queue) { destination in
                destination.colorSpace = isColor ? PixelColorSpace.extendedLinearSRGB.cgColorSpace : nil
                destination.alphaMode = .unpremultiplied
                destination.isFlipped = true
            }
            return ImageBinding(texture)
        }
    }
}

public struct BakedMaterial: Sendable {
    public let rows: any MTLTexture
    public let texel: Float
    public let rowMask: UInt32

    public static let allRows = prefixMask(Int(material_texel_rows))

    public init(rows: any MTLTexture, texel: Float, rowMask: UInt32? = nil) {
        self.rows = rows
        self.texel = texel
        self.rowMask = rowMask ?? Self.prefixMask(rows.arrayLength)
    }

    var extent: SIMD2<Float> { SIMD2(Float(rows.width), Float(rows.height)) * texel }

    fileprivate static func prefixMask(_ count: Int) -> UInt32 { UInt32.max >> max(0, UInt32.bitWidth - count) }
}
