internal import Concurrency
internal import Foundation
internal import Imaging
public import ImagingLayout
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialProgram: Sendable {
    @MemberwiseInit(.public) public struct Domain: Sendable {
        public var placement: material_placement
        public var width: Int
        public var height: Int
        public var positions: (any MTLTexture)? = nil
        public var charts: (any MTLTexture)? = nil
        public var slots: (any MTLTexture)? = nil
        public var continuations: [imaging_continuation] = []
        public var across: metal_wrap_mode_code = .clamp
        public var down: metal_wrap_mode_code = .clamp
        public var overlap: Float = 0
        public var feather: Float = 0
        public var stretch: Float = 1
        public var padding: Int = 0
        public var slot: UInt32 = 0

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_domain {
            var domain = unsafe material_domain()
            unsafe domain.placement = placement
            unsafe domain.positions = try positions.map(library.opaque)
            unsafe domain.charts = try charts.map(library.opaque)
            unsafe domain.slots = try slots.map(library.opaque)
            unsafe (domain.continuations, domain.continuation_count) = (UnsafePointer(arena.list(continuations)), continuations.count)
            unsafe (domain.width, domain.height, domain.across, domain.down) = (UInt32(clamping: width), UInt32(clamping: height), across, down)
            unsafe (domain.overlap, domain.feather, domain.stretch) = (overlap, feather, stretch)
            unsafe (domain.padding, domain.slot) = (UInt32(clamping: padding), slot)
            return unsafe domain
        }
    }

    @MemberwiseInit(.public) public struct Supply: Sendable {
        @Init(label: "_") public var texture: any MTLTexture
        @Init(label: "as") public var lanes: MaterialLanes
        @Init(label: "within") public var radius: Float = 0
        public var basis: material_supply_basis = .finished

        @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_supply {
            let stated = try lanes.record
            return try unsafe material_supply(texture: library.opaque(texture), lanes: stated.lanes, lane_count: stated.count, radius: radius, basis: basis, reserved: 0)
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

    @MemberwiseInit(.public) public struct Outline: Sendable {
        public enum Source: Equatable, Sendable { case mask(Mask), drawing(Drawing) }

        @Init(label: "_") public var source: Source
        public var stock: Region_stock = Region_stock()

        @unsafe fileprivate func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_outline {
            var outline = unsafe material_outline()
            unsafe outline.stock = stock
            switch source {
            case .mask(let mask):
                unsafe outline.mask = try library.opaque(mask.picture)
                unsafe (outline.channel, outline.level, outline.diagonal, outline.capacity) = (mask.channel, mask.level, mask.joinsCorners ? 1 : 0, mask.capacity)
            case .drawing(let drawing):
                try RenderingError.require(drawing.units.isEmpty || drawing.units.count == drawing.paths.count, .parameters)
                let paths = unsafe vector_paths(
                    paths: arena.copy(drawing.paths), path_count: drawing.paths.count, verbs: arena.copy(drawing.verbs), verb_count: drawing.verbs.count, points: arena.copy(drawing.points),
                    point_count: drawing.points.count, weights: arena.copy(drawing.weights), weight_count: drawing.weights.count, samples: nil, sample_count: 0)
                unsafe outline.drawing = arena.stored(
                    material_drawing(paths: arena.copy(CollectionOfOne(paths)), units: arena.buffer(drawing.units), rule: drawing.rule, flatness: drawing.flatness))
            }
            return unsafe outline
        }
    }

    @MemberwiseInit(.public) public struct Environment: Sendable {
        public var supplies: [Supply] = []
        public var relaxation: Relief_relaxation? = nil
        public var exposure: Relief_sky_view? = nil
        public var weathering: Relief_erosion? = nil
        public var wash: material_wash? = nil
        public var grouping: material_grouping? = nil
        public var outline: Outline? = nil
        public var ground: (any MTLTexture)? = nil
        public var runoff: (any MTLTexture)? = nil
        public var rainfall: (any MTLTexture)? = nil
        public var hardness: (any MTLTexture)? = nil
        public var finest: Float = 0

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_environment {
            let passes = try unsafe material_passes(
                relaxation: arena.stored(relaxation), exposure: arena.stored(exposure), weathering: arena.stored(weathering), wash: arena.stored(wash), grouping: arena.stored(grouping),
                outline: arena.stored(outline.map { outline throws(RenderingError) in try unsafe outline.record(in: library, arena: arena) }), ground: ground.map(library.opaque), runoff: runoff.map(library.opaque),
                rainfall: rainfall.map(library.opaque), hardness: hardness.map(library.opaque), finest: finest, reserved: 0)
            let stated = try unsafe supplies.map { supply throws(RenderingError) in try unsafe supply.record(in: library) }
            return unsafe material_environment(supplies: arena.buffer(stated), supply_count: stated.count, passes: passes)
        }
    }

    @MemberwiseInit(.public) public struct ImageBinding: Sendable {
        @Init(label: "_") public let texture: any MTLTexture
        @Init(.public, default: nil, label: "holding") fileprivate let owner: (any Sendable)?
    }

    let library: MaterialLibrary
    let handle: material_program
    public var width: Float { domain(texels: SIMD2(1, 1)).placement.texel }

    public var radii: [Float] {
        withExtendedLifetime(self) {
            let count = unsafe library.runtime.program_radii_read(handle, nil, 0)
            return unsafe [Float](unsafeUninitializedCapacity: count) { radii, filled in filled = unsafe min(count, library.runtime.program_radii_read(handle, radii.baseAddress, count)) }
        }
    }

    // --- [PROGRAMS]

    @concurrent public convenience init(_ material: Material, in library: MaterialLibrary) async throws(RenderingError) { try await self.init(MaterialDesign(material, in: library)) }

    @concurrent public convenience init(_ design: MaterialDesign) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let pictures = design.library.pictures
        let resolved = try await Set(design.images.lazy.compactMap(\.picture)).concurrentMap { picture async throws(RenderingError) in
            do throws(RenderingError) { return (picture, try await pictures.picture(PictureCache.Source(picture: picture))) } catch {
                throw error.shown(at: design.images.first { image in image.picture == picture }?.place)
            }
        }
        let bindings = Dictionary(uniqueKeysWithValues: resolved)
        try self.init(design) { image in image.picture.flatMap { picture in bindings[picture] } }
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
        self.library = library
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.program_destroy(handle) } }

    // --- [BAKING]

    public func domain(spanning width: Float = 0, texels: SIMD2<Int>) -> Domain {
        let usual = withExtendedLifetime(self) { unsafe library.runtime.program_domain_read(handle, width, UInt32(clamping: texels.x), UInt32(clamping: texels.y)) }
        return unsafe Domain(
            placement: usual.placement, width: texels.x, height: texels.y, across: usual.across, down: usual.down, overlap: usual.overlap, feather: usual.feather, stretch: usual.stretch)
    }

    @concurrent public func baked(
        over domain: Domain, rowMask: UInt64 = MaterialMaps.allRows, environment: Environment? = nil, pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) -> MaterialMaps { try await MaterialBake(self, over: domain, in: environment, pace: pace).maps(of: rowMask) }

    @concurrent public func sample(_ property: material_property, at points: [SIMD3<Float>], footprint: Float) async throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.checkCancellation()
        defer { withExtendedLifetime(self) {} }
        let places = points.map(packed_float3.init)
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        func same<Record: BitwiseCopyable>(_ first: Record?, _ second: Record?) -> Bool {
            switch (first, second) {
            case (let first?, let second?): identical(first, second)
            case (nil, nil): true
            case (nil, _?), (_?, nil): false
            }
        }
        return one.supplies == other.supplies && same(one.relaxation, other.relaxation) && same(one.exposure, other.exposure) && same(one.weathering, other.weathering) && same(one.wash, other.wash)
            && same(one.grouping, other.grouping) && one.outline == other.outline && one.finest == other.finest
            && [one.ground, one.runoff, one.rainfall, one.hardness].elementsEqual([other.ground, other.runoff, other.rainfall, other.hardness], by: ===)
    }
}
