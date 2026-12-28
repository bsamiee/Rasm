internal import Concurrency
internal import Foundation
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialLanes: Sendable {
    case every(material_property, in: ClosedRange<Float> = 0...0)
    case each([material_lane])

    var record: (lanes: (material_lane, material_lane, material_lane, material_lane), count: UInt32) {
        get throws(RenderingError) {
            let (stated, count) =
                switch self {
                case .every(let property, let range): ([material_lane(property: property, lane: 0, least: range.lowerBound, most: range.upperBound)], 0)
                case .each(let lanes): (lanes, lanes.count)
                }
            try RenderingError.require((1...4).contains(stated.count), .capacity(stated.count, limit: 4))
            let lane = { (index: Int) in stated[min(index, stated.count - 1)] }
            return ((lane(0), lane(1), lane(2), lane(3)), UInt32(count))
        }
    }
}

@safe public final class MaterialBake: Sendable {
    public struct Plane: @unsafe LibraryRecord, Sendable {
        public var texture: any MTLTexture
        public var lanes: MaterialLanes
        public var light: shading_viewing_lamp?

        public init(_ lanes: MaterialLanes, into texture: any MTLTexture, under light: shading_viewing_lamp? = nil) { (self.texture, self.lanes, self.light) = (texture, lanes, light) }

        public init(_ property: material_property, into texture: any MTLTexture, range: ClosedRange<Float> = 0...0, under light: shading_viewing_lamp? = nil) {
            self.init(.every(property, in: range), into: texture, under: light)
        }

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_plane {
            let stated = try lanes.record
            return try unsafe material_plane(texture: library.opaque(texture), lanes: stated.lanes, lane_count: stated.count, reserved: 0, light: arena.stored(light))
        }
    }

    @MemberwiseInit(.public) public struct Window: @unsafe LibraryRecord, Sendable {
        public var planes: [Plane] = []
        public var rows: (any MTLTexture)? = nil
        public var rowMask: UInt64 = MaterialMaps.allRows
        public var first: shading_kernel_origin = .init()
        public var reduction: UInt32 = 1

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_window {
            var window = unsafe material_window()
            unsafe (window.planes, window.plane_count) = try arena.lowered(planes, in: library)
            unsafe window.rows = try rows.map(library.opaque)
            unsafe window.row_mask = rows == nil ? 0 : rowMask
            unsafe window.first = first
            unsafe window.reduction = reduction
            return unsafe window
        }
    }

    @MemberwiseInit(.public) public struct Instance: @unsafe LibraryRecord, Sendable {
        public struct Given: Hashable, Sendable {
            fileprivate let stage: String
            fileprivate let place: String?
            fileprivate let rows: Data

            public init<Row: BitwiseCopyable>(_ rows: [Row], at place: String? = nil) {
                (stage, self.place, self.rows) = (String(describing: Row.self), place, rows.withUnsafeBytes { bytes in unsafe Data(bytes) })
            }
        }

        public var textures: [(any MTLTexture)?] = []
        public var walls: [MaterialWall] = []
        public var given: [Given] = []
        public var object: UInt32 = 0
        public var instance: UInt32 = 0
        public var face: UInt32 = 0

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_instance {
            let held = try unsafe textures.map { texture throws(RenderingError) in try unsafe texture.map(library.opaque) }
            let walls = unsafe walls.map { wall in unsafe wall.record(in: arena) }
            let own = unsafe walls.isEmpty
                ? [] : [Self.node(String(describing: material_unit_object.self), at: nil, holding: arena.copy(walls), size: walls.count * MemoryLayout<material_unit_object>.stride, in: arena)]
            let nodes = unsafe own + given.map { rows in unsafe Self.node(rows.stage, at: rows.place, holding: arena.copy(rows.rows), size: rows.rows.count, in: arena) }
            var record = unsafe material_instance()
            unsafe (record.given, record.given_count) = (arena.buffer(nodes), nodes.count)
            unsafe record.textures = arena.buffer(held)
            unsafe record.texture_count = held.count
            unsafe (record.object, record.instance, record.face) = (object, instance, face)
            return unsafe record
        }

        @unsafe private static func node(_ stage: String, at place: String?, holding rows: UnsafeRawPointer, size: Int, in arena: RecordArena) -> material_node {
            unsafe material_node(
                stage: arena.text(stage), place: place.map(arena.text), record: rows, standard: nil, size: size, controls: nil, control_count: 0, held: nil, held_count: 0, entries: nil,
                entry_count: 0, stated: nil, stated_count: 0, before: 0, second: 0)
        }
    }

    let library: MaterialLibrary
    private let handle: material_bake
    private let turns = AsyncLock()
    public let domain: MaterialProgram.Domain

    public init(
        _ program: MaterialProgram, over domain: MaterialProgram.Domain, as instance: Instance? = nil, in environment: MaterialProgram.Environment? = nil, memory: Float = 0,
        pace: scheduling_pace = scheduling_pace.shared
    ) throws(RenderingError) {
        let library = program.library
        let arena = RecordArena()
        defer { withExtendedLifetime((program, domain, instance, environment, arena)) {} }
        let (given, surroundings) = try unsafe (arena.lowered(instance, in: library), arena.lowered(environment, in: library))
        let grid = try unsafe arena.copy(CollectionOfOne(domain.record(in: library, arena: arena)))
        (self.library, self.domain) = (library, domain)
        unsafe handle = try library.runtime.made { bake, error in unsafe library.runtime.bake_create(program.handle, given, grid, surroundings, memory, pace, bake, error) }
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.bake_destroy(handle) } }

    // --- [PLANNING]

    public var cost: material_cost { withExtendedLifetime(self) { unsafe library.runtime.bake_cost_read(handle) } }

    @concurrent public func edit(
        to program: MaterialProgram, as instance: Instance? = nil, in environment: MaterialProgram.Environment? = nil
    ) async throws(RenderingError) {
        try library.require(program.library)
        try await turns.withLock { () throws(RenderingError) in
            let arena = RecordArena()
            defer { withExtendedLifetime((self, program, instance, environment, arena)) {} }
            let (given, surroundings) = try unsafe (arena.lowered(instance, in: library), arena.lowered(environment, in: library))
            try unsafe library.runtime.settled { error in unsafe library.runtime.bake_edit(handle, program.handle, given, surroundings, error) }
        }
    }

    // --- [WRITING]

    @concurrent public func measure(of rowMask: UInt64 = 0, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> material_measure {
        var measure = material_measure()
        try await turns.advance(reporting: progress) { parts, cancelled, share throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.bake_measure(handle, rowMask, parts, cancelled, share, &measure, error) }
        }
        return measure
    }

    @concurrent public func write(_ window: Window, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) {
        let arena = RecordArena()
        defer { withExtendedLifetime((window, arena)) {} }
        let record = try unsafe arena.copy(CollectionOfOne(window.record(in: library, arena: arena)))
        try await turns.advance(reporting: progress) { parts, cancelled, share throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.bake_write(handle, record, nil, parts, cancelled, share, error) }
        }
    }

    public func encode(_ window: Window, into commands: any MTLCommandBuffer) throws(RenderingError) {
        try RenderingError.require(commands.device === library.device, .sameDevice)
        let arena = RecordArena()
        defer { withExtendedLifetime((self, window, arena, commands)) {} }
        let record = try unsafe arena.copy(CollectionOfOne(window.record(in: library, arena: arena)))
        try unsafe library.runtime.settled { error in
            unsafe library.runtime.bake_write(handle, record, Unmanaged.passUnretained(commands as AnyObject).toOpaque(), 0, nil, nil, error)
        }
    }

    @concurrent public func maps(
        of rowMask: UInt64 = MaterialMaps.allRows, storage: MTLStorageMode = .private, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> MaterialMaps {
        let measure = try await measure(of: rowMask)
        let extent = SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel
        switch measure.varying & rowMask {
        case 0: return MaterialMaps(uniform: measure.least, extent: extent)
        case let varying:
            let descriptor = MTLTextureDescriptor()
            descriptor.textureType = .type2DArray
            descriptor.pixelFormat = .rgba32Float
            (descriptor.width, descriptor.height, descriptor.arrayLength) = (domain.width, domain.height, varying.nonzeroBitCount)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = storage
            let rows = try library.device.texture(descriptor)
            try await write(Window(rows: rows, rowMask: varying), progress: progress)
            return MaterialMaps(rows: rows, texel: domain.placement.texel, rowMask: varying, uniform: measure.least)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLanes: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        switch (one, other) {
        case (.every(let property, let range), .every(let second, let limits)): property == second && range == limits
        case (.each(let lanes), .each(let others)): lanes.elementsEqual(others, by: identical)
        case (.every, .each), (.each, .every): false
        }
    }
}

extension MaterialBake.Instance: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        (one.object, one.instance, one.face, one.walls, one.given) == (other.object, other.instance, other.face, other.walls, other.given) && one.textures.elementsEqual(other.textures, by: ===)
    }
}

extension AsyncLock where Key == Never {
    @safe func advance(
        reporting progress: (@Sendable (Double) async -> Void)?, _ step: (UInt32, UnsafePointer<UInt32>, UnsafeMutablePointer<Double>) throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        func next() async throws(RenderingError) -> Double? {
            var share = 0.0
            try await AtomicCell.stopping { signal throws(RenderingError) in try unsafe step(progress == nil ? 0 : 1, signal, &share) }
            await progress?(share)
            return share < 1 ? share : nil
        }
        try await withLock { () async throws(RenderingError) in while let _ = try await next() {} }
    }
}
