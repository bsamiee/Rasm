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
        public var placement: material_placement
        public var width: Int
        public var height: Int
        public var positions: (any MTLTexture)? = nil
        public var charts: (any MTLTexture)? = nil
        public var across: metal_wrap_mode_code = .clamp
        public var down: metal_wrap_mode_code = .clamp
        public var overlap: Float = 0
        public var feather: Float = 0
        public var padding: Int = 0
        public var first: metal_grid_origin = .init()
        public var reduction: UInt32 = 1

        public static func tile(spanning width: Float, texels: SIMD2<Int>) -> Self {
            let pitch = width / Float(texels.x)
            return Self(
                placement: material_placement(origin: packed_float3(), texel: pitch, turn: metal_packed_quaternion(0, 0, 0, 1)), width: texels.x, height: texels.y, across: .periodic, down: .periodic,
                overlap: pitch * Float(min(texels.x, texels.y)) / 8)
        }

        @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_domain {
            try unsafe material_domain(
                placement: placement, positions: positions.map(library.opaque), charts: charts.map(library.opaque), width: UInt32(clamping: width), height: UInt32(clamping: height), across: across,
                down: down, overlap: overlap, feather: feather, padding: UInt32(clamping: padding), reserved: 0)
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

        @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_given {
            try unsafe material_given(
                relief: relief.map(library.opaque), normals: normals.map(library.opaque), sky: sky.map(library.opaque), curvature: curvature.map(library.opaque), ground: ground.map(library.opaque),
                runoff: runoff.map(library.opaque), regions: regions.map(library.opaque), hardness: hardness.map(library.opaque), supply: supply.map(library.opaque), mesh: mesh.map(library.opaque))
        }
    }

    @MemberwiseInit(.public) public struct Outline: Sendable {
        @Init(label: "_") public var mask: any MTLTexture
        public var channel: UInt32 = 0
        public var level: Float = 0
        public var joinsCorners: Bool = false
        public var capacity: UInt32 = 0
        public var stock: Region_stock = Region_stock()

        @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_outline {
            try unsafe material_outline(mask: library.opaque(mask), channel: channel, level: level, diagonal: joinsCorners ? 1 : 0, capacity: capacity, stock: stock)
        }
    }

    @MemberwiseInit(.public) public struct Environment: Sendable {
        public var given: Given = Given()
        public var relaxation: Relief_relaxation? = nil
        public var exposure: Relief_exposure? = nil
        public var weathering: Relief_weathering? = nil
        public var wash: material_wash? = nil
        public var grouping: material_grouping? = nil
        public var outline: Outline? = nil
        public var finest: Float = 0

        public static func measured(over domain: Domain, given: Given = Given()) -> Self { Self(given: given, exposure: Relief_exposure(), finest: domain.placement.texel) }

        @unsafe fileprivate func record(in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> material_environment {
            let passes = try unsafe material_passes(
                relaxation: arena.stored(relaxation), exposure: arena.stored(exposure), weathering: arena.stored(weathering), wash: arena.stored(wash), grouping: arena.stored(grouping),
                outline: arena.stored(outline.map { outline throws(RenderingError) in try unsafe outline.record(in: library) }), finest: finest, reserved: 0)
            return try unsafe material_environment(given: given.record(in: library), passes: passes)
        }
    }

    @MemberwiseInit(.public) public struct Plane: Sendable {
        @Init(label: "_") public var property: material_property
        @Init(label: "into") public var texture: any MTLTexture
        public var range: ClosedRange<Float> = 0...0
    }

    @MemberwiseInit(.public) public struct ImageBinding: Sendable {
        @Init(label: "_") public let texture: any MTLTexture
        @Init(.public, default: nil, label: "holding") fileprivate let owner: (any Sendable)?
    }

    let library: MaterialLibrary
    let handle: material_program
    package let stages: [(stage: MaterialLibrary.Stage, preset: String?)]
    public var width: Float { stages.last { $0.stage.role == .substance }?.stage.width ?? stages.last?.stage.width ?? material_sheet.quick.size }
    private let isWeathered: Bool

    // --- [PROGRAMS]

    public convenience init(_ material: Material, in library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((library, arena, material)) {} }
        let graph = try unsafe material.graph(in: library, arena: arena)
        let handle = try unsafe library.runtime.made { program, error in unsafe library.runtime.program_create(library.handle, graph, program, error) }
        unsafe self.init(handle, in: library)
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
        let owners = images.compactMap { $0?.owner }
        let backing = owners.isEmpty ? nil : NSArray(array: owners)
        defer { withExtendedLifetime((design, images, backing)) {} }
        let textures = try unsafe images.map { binding throws(RenderingError) in try unsafe (binding?.texture).map(library.opaque) }
        let handle = try unsafe library.runtime.made { program, error in
            textures.withUnsafeBufferPointer { held in
                unsafe library.runtime.design_compile(design.handle, held.baseAddress, held.count, backing.map { unsafe Unmanaged.passUnretained($0).toOpaque() }, program, error)
            }
        }
        unsafe self.init(handle, in: library)
    }

    @unsafe private init(_ handle: material_program, in library: MaterialLibrary) {
        let stated = unsafe library.runtime.program_graph_read(handle).pointee
        stages = unsafe UnsafeBufferPointer(start: stated.nodes, count: stated.count).compactMap { node in
            let stage = unsafe library.stages[String(cString: node.stage)]
            let preset = unsafe node.base.map { unsafe String(cString: $0) }
            return stage.map { ($0, preset) }
        }
        self.library = library
        isWeathered = unsafe stated.formed > 0 && stated.formed < stated.count
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.program_destroy(handle) } }

    // --- [BAKING]

    @concurrent public func bake(
        _ planes: [Plane], over domain: Domain, rows: (any MTLTexture)? = nil, rowMask: UInt32? = nil, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let arena = Arena()
        defer { withExtendedLifetime((self, arena, planes, domain, rows, environment)) {} }
        let bake = try unsafe record(of: planes, over: domain, rows: rows, rowMask: rowMask, environment: environment, pace: pace, in: arena)
        try unsafe library.runtime.settled { error in unsafe library.runtime.program_bake(handle, bake, error) }
    }

    public func encode(
        _ planes: [Plane], over domain: Domain, rows: (any MTLTexture)? = nil, rowMask: UInt32? = nil, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared,
        into commands: any MTLCommandBuffer
    ) throws(RenderingError) {
        try RenderingError.require(commands.device === library.device, .sameDevice)
        let arena = Arena()
        let bake = try unsafe record(of: planes, over: domain, rows: rows, rowMask: rowMask, environment: environment, pace: pace, in: arena)
        defer { withExtendedLifetime((self, arena, planes, domain, rows, environment, commands)) {} }
        try unsafe library.runtime.settled { error in unsafe library.runtime.program_encode(handle, Unmanaged.passUnretained(commands as AnyObject).toOpaque(), bake, error) }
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

    @concurrent public func sample(_ property: material_property, at points: [SIMD3<Float>], footprint: Float) async throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.checkCancellation()
        defer { withExtendedLifetime(self) {} }
        let places = points.map { point in packed_float3(x: point.x, y: point.y, z: point.z) }
        var values = [SIMD4<Float>](repeating: .zero, count: points.count)
        try values.withUnsafeMutableBufferPointer { values throws(RenderingError) in
            try unsafe library.runtime.settled { error in
                switch values.baseAddress {
                case let first?: unsafe library.runtime.program_sample(handle, places, places.count, footprint, property, first, error)
                case nil: .done
                }
            }
        }
        return values
    }

    @unsafe private func record(
        of planes: [Plane], over domain: Domain, rows: (any MTLTexture)?, rowMask: UInt32?, environment: Environment?, pace: scheduling_pace, in arena: Arena
    ) throws(RenderingError) -> UnsafePointer<material_bake> {
        let stored = try unsafe planes.map { plane throws(RenderingError) in
            try unsafe material_plane(texture: library.opaque(plane.texture), property: plane.property, least: plane.range.lowerBound, most: plane.range.upperBound, reserved: 0)
        }
        let surroundings = environment ?? (isWeathered ? .measured(over: domain) : Environment())
        return try unsafe arena.copy(
            CollectionOfOne(
                material_bake(
                    domain: domain.record(in: library), environment: surroundings.record(in: library, arena: arena), planes: arena.copy(stored), plane_count: stored.count,
                    rows: rows.map(library.opaque), row_mask: rows.map { rowMask ?? BakedMaterial.prefixMask($0.arrayLength) } ?? 0, pace: pace, first: domain.first, reduction: domain.reduction)))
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
