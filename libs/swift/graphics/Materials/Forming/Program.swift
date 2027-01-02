internal import Algorithms
internal import Concurrency
internal import Dispatch
internal import Encoding
internal import Foundation
public import Imaging
public import ImagingLayout
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
internal import ParametersLayout
public import Rendering
public import SchedulingLayout
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialProgram: Sendable {
    @MemberwiseInit(.public) public struct Domain: @unsafe LibraryRecord, Sendable {
        public var placement: material_placement
        public var width: Int
        public var height: Int
        public var positions: (any MTLTexture)? = nil
        public var charts: (any MTLTexture)? = nil
        public var slots: (any MTLTexture)? = nil
        public var continuations: [imaging_continuation] = []
        public var across: shading_texture_wrap = .clamp
        public var down: shading_texture_wrap = .clamp
        public var overlap: Float = 0
        public var feather: Float = 0
        public var stretch: Float = 1
        public var padding: Int = 0
        public var slot: UInt32 = 0

        public var extent: SIMD2<Float> { SIMD2(Float(width), Float(height)) * placement.texel }
        var isPartial: Bool { positions != nil || slots != nil }

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_domain {
            try RenderingError.require(width > 0 && height > 0, .parameters)
            let columns = try UInt32(whole: width, at: "width")
            let rows = try UInt32(whole: height, at: "height")
            let border = try UInt32(whole: padding, at: "padding")
            return try unsafe material_domain(
                placement: placement, positions: positions.map(library.unretained), charts: charts.map(library.unretained), slots: slots.map(library.unretained),
                continuations: arena.buffer(continuations), continuation_count: continuations.count, width: columns, height: rows, across: across, down: down, overlap: overlap, feather: feather,
                stretch: stretch, padding: border, slot: slot, reserved: 0)
        }
    }

    @MemberwiseInit(.public) public struct Supply: @unsafe LibraryRecord, Sendable {
        @Init(label: "_") public var texture: any MTLTexture
        @Init(label: "as") public var lanes: MaterialLanes
        @Init(label: "within") public var radius: Float = 0
        public var basis: material_supply_basis = .finished

        @unsafe func record(in library: MaterialLibrary, arena _: RecordArena) throws(RenderingError) -> material_supply {
            let stated = try lanes.record
            return try unsafe material_supply(texture: library.unretained(texture), lanes: stated.lanes, lane_count: stated.count, radius: radius, basis: basis, reserved: 0)
        }
    }

    @MemberwiseInit(.public) public struct Mask: Sendable {
        @Init(label: "_") public var picture: any MTLTexture
        public var channel: UInt32 = 0
        public var level: Float = 0
        public var joinsCorners: Bool = false
        public var capacity: UInt32 = 0
    }

    @MemberwiseInit(.public) public struct Drawing: Sendable {
        public var paths: [vector_path]
        public var verbs: [vector_verb]
        public var points: [SIMD2<Float>]
        public var weights: [Float] = []
        public var units: [material_set_unit] = []
        public var rule: vector_fill_rule = .nonzero
        public var flatness: Float = 0
    }

    @MemberwiseInit(.public) public struct Outline: @unsafe LibraryRecord, Sendable {
        public enum Source: Equatable, Sendable {
            case mask(Mask)
            case drawing(Drawing)
        }

        @Init(label: "_") public var source: Source
        public var stock: imaging_region_stock = imaging_region_stock()

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_outline {
            var outline = unsafe material_outline()
            unsafe outline.stock = stock
            switch source {
            case .mask(let mask):
                unsafe outline.mask = try library.unretained(mask.picture)
                unsafe (outline.channel, outline.level, outline.diagonal, outline.capacity) = (mask.channel, mask.level, mask.joinsCorners ? 1 : 0, mask.capacity)
            case .drawing(let drawing):
                try RenderingError.require(drawing.units.isEmpty || drawing.units.count == drawing.paths.count, .parameters)
                let paths = unsafe vector_paths(
                    paths: arena.copy(drawing.paths), path_count: drawing.paths.count, verbs: arena.copy(drawing.verbs), verb_count: drawing.verbs.count, points: arena.copy(drawing.points),
                    point_count: drawing.points.count, weights: arena.copy(drawing.weights), weight_count: drawing.weights.count, samples: nil, sample_count: 0)
                unsafe outline.drawing = arena.value(material_drawing(paths: arena.value(paths), units: arena.buffer(drawing.units), rule: drawing.rule, flatness: drawing.flatness))
            }
            return unsafe outline
        }
    }

    @MemberwiseInit(.public) public struct Environment: @unsafe LibraryRecord, Sendable {
        public var supplies: [Supply] = []
        public var cycles: UInt32? = nil
        public var exposure: imaging_relief_sky_view? = nil
        public var weathering: imaging_relief_erosion? = nil
        public var wash: material_wash? = nil
        public var grouping: material_grouping? = nil
        public var outline: Outline? = nil
        public var finest: Float = 0
        public var reach: Float = 0

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_environment {
            let passes = try unsafe material_passes(
                cycles: arena.stored(cycles), exposure: arena.stored(exposure), weathering: arena.stored(weathering), wash: arena.stored(wash), grouping: arena.stored(grouping),
                outline: arena.lowered(outline, in: library), finest: finest, reach: reach)
            let stated = try unsafe arena.lowered(supplies, in: library)
            return unsafe material_environment(supplies: stated.first, supply_count: stated.count, passes: passes)
        }
    }

    @MemberwiseInit(.public) public struct ImageBinding: Sendable {
        @Init(label: "_") public let texture: any MTLTexture
        @Init(.public, default: nil, label: "holding") fileprivate let owner: (any Sendable)?
    }

    public let library: MaterialLibrary
    let handle: material_program
    public let images: [MaterialDesign.Image]

    @concurrent public convenience init(_ material: Material, in library: MaterialLibrary) async throws(RenderingError) { try await self.init(MaterialDesign(material, in: library)) }
    @concurrent public convenience init(_ design: MaterialDesign) async throws(RenderingError) { try await self.init(design, showing: design.compilationRevision) }

    @concurrent convenience init(_ design: MaterialDesign, showing revision: MaterialDesign.Revision) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let cache = try design.library.requiredPictures
        let uses = zip(design.images, revision.pictures).lazy.compactMap { image, key in key.map { key in (key, image.place) } }
        let slots = OrderedDictionary(uses) { first, _ in first }
        let resolved: [ImageBinding] =
            try await slots.isEmpty
            ? []
            : slots.elements.concurrentMap { key, place async throws(RenderingError) in
                try await RenderingError.placed(at: place) { () async throws(RenderingError) in try await ImageBinding(cache.texture(of: key)) }
            }
        try self.init(design, showing: revision, textures: revision.pictures.map { key in key.flatMap(slots.index(forKey:)).map { resolved[$0].texture } })
    }

    public convenience init(_ design: MaterialDesign, resolving resolve: (MaterialDesign.Image) throws(RenderingError) -> ImageBinding?) throws(RenderingError) {
        _ = try design.library.requiredDevice
        try RenderingError.checkCancellation()
        let revision = design.compilationRevision
        let bindings = try design.images.map(resolve)
        let textures = try bindings.map { binding throws(RenderingError) in try (binding?.texture).map(design.library.resident) }
        try self.init(design, showing: revision, textures: textures, holding: bindings.compactMap { binding in binding?.owner })
    }

    private init(_ design: MaterialDesign, showing revision: MaterialDesign.Revision, textures: [(any MTLTexture)?], holding owners: [any Sendable] = []) throws(RenderingError) {
        try revision.requireCurrent()
        let library = design.library
        let backing: AnyObject = owners.isEmpty ? library.storage : NSArray(array: owners + [library.storage])
        defer { extendLifetime((design, backing)) }
        unsafe handle = try library.made { program, error in
            unsafe library.runtime.design_compile(design.handle, textures, textures.count, Unmanaged.passUnretained(backing).toOpaque(), program, error)
        }
        (self.library, images) = (library, design.images)
        try revision.requireCurrent()
    }

    deinit {
        unsafe library.runtime.program_destroy(handle)
        extendLifetime(library)
    }

    public var width: Float { domain(texels: SIMD2(1, 1)).placement.texel }
    public var seed: UInt32 { MaterialGraph.program(self).seed }
    public var steps: [MaterialDesign.Step] { MaterialGraph.program(self).steps(areFields: false) }
    public var fields: [MaterialDesign.Step] { MaterialGraph.program(self).steps(areFields: true) }
    public var weathered: Range<Int> { MaterialGraph.program(self).weathered }

    public var radii: [Float] {
        withExtendedLifetime(self) {
            let count = unsafe library.runtime.program_radii_read(handle, nil, 0)
            return unsafe count == 0
                ? [] : [Float](unsafeUninitializedCapacity: count) { radii, filled in filled = unsafe min(count, library.runtime.program_radii_read(handle, radii.baseAddress, count)) }
        }
    }

    public func domain(spanning width: Float = 0, texels: SIMD2<Int>) -> Domain {
        defer { extendLifetime(self) }
        let usual = unsafe library.runtime.program_domain_read(handle, width, UInt32(exactly: texels.x) ?? 0, UInt32(exactly: texels.y) ?? 0)
        return unsafe Domain(
            placement: usual.placement, width: texels.x, height: texels.y, across: usual.across, down: usual.down, overlap: usual.overlap, feather: usual.feather, stretch: usual.stretch,
            padding: Int(usual.padding), slot: usual.slot)
    }

    @concurrent public func baked(
        over domain: Domain, rowMask: UInt64 = MaterialMaps.allRows, as instance: MaterialBake.Instance? = nil, environment: Environment? = nil, memory: Float = 0, pace: scheduling_pace = .shared,
        storage: MTLStorageMode = .private, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> MaterialMaps {
        try await MaterialBake(self, over: domain, as: instance, in: environment, memory: memory, pace: pace).maps(of: rowMask, storage: storage, progress: progress)
    }

    @concurrent public func sample(_ property: material_property, at points: [SIMD3<Float>], footprint: Float, within memory: PixelBudget = .memory) async throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.checkCancellation()
        switch points.count {
        case 0: return []
        case let count:
            let output = try memory.admit(width: count, height: 1, bytesPerPixel: MemoryLayout<SIMD4<Float>>.stride)
            let stride = MemoryLayout<packed_float3>.stride
            let capacity = min(count, (memory.bytes - output) / stride)
            try RenderingError.require(capacity > 0, .capacity(output + stride, limit: memory.bytes))
            return try await memory.holding(output + stride * capacity) { () async throws(RenderingError) in
                try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) { () throws(RenderingError) in
                    defer { extendLifetime(self) }
                    return try unsafe [SIMD4<Float>](unsafeUninitializedCapacity: count) { values, filled throws(RenderingError) in
                        try points.chunks(ofCount: capacity).forEach { batch throws(RenderingError) in
                            try RenderingError.checkCancellation()
                            let places = batch.map(packed_float3.init)
                            try unsafe library.settled { error in
                                unsafe library.runtime.program_sample(handle, places, places.count, footprint, property, values.baseAddress.unsafelyUnwrapped.advanced(by: filled), error)
                            }
                            filled += places.count
                        }
                        try RenderingError.checkCancellation()
                    }
                }
            }
        }
    }

    @safe func forming<Handle>(
        over domain: Domain, as instance: MaterialBake.Instance?, in environment: Environment?,
        _ make: (UnsafePointer<material_instance>?, UnsafePointer<material_domain>, UnsafePointer<material_environment>?, UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<UnsafeMutableRawPointer?>)
            -> scheduling_status
    ) throws(RenderingError) -> Handle {
        defer { extendLifetime(domain) }
        return try lending(as: instance, in: environment) { arena, given, surroundings throws(RenderingError) in
            var grid = try unsafe domain.record(in: library, arena: arena)
            return try unsafe library.made { result, error in unsafe make(given, &grid, surroundings, result, error) }
        }
    }

    @safe func lending<Answer>(
        as instance: MaterialBake.Instance?, in environment: Environment?,
        _ body: (RecordArena, UnsafePointer<material_instance>?, UnsafePointer<material_environment>?) throws(RenderingError) -> Answer
    ) throws(RenderingError) -> Answer {
        defer { extendLifetime((self, instance, environment)) }
        return try RecordArena.with { arena throws(RenderingError) in try unsafe body(arena, arena.lowered(instance, in: library), arena.lowered(environment, in: library)) }
    }
}

extension MaterialProgram.Supply: Equatable {
    public static func == (one: Self, other: Self) -> Bool { one.texture === other.texture && one.lanes == other.lanes && one.radius == other.radius && one.basis == other.basis }
}

extension MaterialProgram.Mask: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        one.picture === other.picture && (one.channel, one.level, one.joinsCorners, one.capacity) == (other.channel, other.level, other.joinsCorners, other.capacity)
    }
}

extension MaterialProgram.Drawing: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        (one.verbs, one.points, one.weights, one.rule, one.flatness) == (other.verbs, other.points, other.weights, other.rule, other.flatness) && one.paths.elementsEqual(other.paths, by: identical)
            && one.units.elementsEqual(other.units, by: identical)
    }
}

extension MaterialProgram.Outline: Equatable { public static func == (one: Self, other: Self) -> Bool { one.source == other.source && identical(one.stock, other.stock) } }

extension MaterialProgram.Environment: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        one.cycles == other.cycles && one.finest == other.finest && one.reach == other.reach && same(one.exposure, other.exposure) && same(one.weathering, other.weathering)
            && same(one.wash, other.wash) && same(one.grouping, other.grouping) && one.supplies == other.supplies && one.outline == other.outline
    }

    private static func same<Record: BitwiseCopyable>(_ one: Record?, _ other: Record?) -> Bool {
        switch (one, other) {
        case (let one?, let other?): identical(one, other)
        case (nil, nil): true
        case (.some, nil), (nil, .some): false
        }
    }
}
