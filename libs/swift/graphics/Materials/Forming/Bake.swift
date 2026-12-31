internal import AsyncAlgorithms
internal import Concurrency
internal import Foundation
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout
internal import Synchronization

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

extension MaterialLanes: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        switch (one, other) {
        case (.every(let property, let range), .every(let second, let limits)): property == second && range == limits
        case (.each(let lanes), .each(let others)): lanes.elementsEqual(others, by: identical)
        case (.every, .each), (.each, .every): false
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
            return try unsafe material_plane(texture: library.unretained(texture), lanes: stated.lanes, lane_count: stated.count, reserved: 0, light: arena.stored(light))
        }
    }

    @MemberwiseInit(.public) public struct Window: @unsafe LibraryRecord, Sendable {
        public var planes: [Plane] = []
        public var rows: (any MTLTexture)? = nil
        public var rowMask: UInt64 = MaterialMaps.allRows
        public var first: shading_kernel_origin = .init()
        public var reduction: UInt32 = 1

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_window {
            let records = try unsafe arena.lowered(planes, in: library)
            return try unsafe material_window(
                planes: records.first, plane_count: records.count, rows: rows.map(library.unretained), row_mask: rows == nil ? 0 : rowMask, first: first, reduction: reduction, reserved: 0)
        }
    }

    @MemberwiseInit(.public) public struct Instance: @unsafe LibraryRecord, Sendable {
        public struct Given: Hashable, Sendable {
            fileprivate let stage: String
            fileprivate let place: String?
            fileprivate let rows: Data
            fileprivate let refusals: [RenderingError.Refusal]
            private let owner: (any AnyObject & Sendable)?

            public init<Row: BitwiseCopyable>(_ rows: [Row], at place: String? = nil) { self.init(rows, at: place, owner: nil) }
            @unsafe public init<Row: BitwiseCopyable>(_ rows: [Row], at place: String? = nil, holding owner: any AnyObject & Sendable) { self.init(rows, at: place, owner: owner) }

            private init<Row: BitwiseCopyable>(_ rows: [Row], at place: String?, owner: (any AnyObject & Sendable)?) {
                let layout = RecordLayout(of: Row.self)
                (stage, self.place, self.owner) = (String(describing: Row.self), place, owner)
                refusals = owner == nil ? layout.unowned(in: rows.span) : []
                self.rows = Data(layout.bytes(copying: rows.span))
            }

            public static func == (one: Self, other: Self) -> Bool { (one.stage, one.place, one.rows) == (other.stage, other.place, other.rows) && one.owner === other.owner }

            public func hash(into hasher: inout Hasher) {
                hasher.combine(stage)
                hasher.combine(place)
                hasher.combine(rows)
                hasher.combine(owner.map(ObjectIdentifier.init))
            }
        }

        public var textures: [(any MTLTexture)?] = []
        public var walls: [MaterialWall] = []
        public var given: [Given] = []
        public var object: UInt32 = 0
        public var instance: UInt32 = 0
        public var face: UInt32 = 0

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_instance {
            try RenderingError.require(none: given.flatMap(\.refusals))
            let held = try textures.map { texture throws(RenderingError) in try texture.map(library.resident) }
            let walls = try unsafe walls.map { wall throws(RenderingError) in try unsafe wall.record(in: arena) }
            let own =
                unsafe walls.isEmpty
                ? [] : [Self.node(String(describing: material_unit_object.self), at: nil, holding: arena.copy(walls), size: walls.count * MemoryLayout<material_unit_object>.stride, in: arena)]
            let nodes = unsafe own + given.map { rows in unsafe Self.node(rows.stage, at: rows.place, holding: arena.copy(rows.rows), size: rows.rows.count, in: arena) }
            return unsafe material_instance(
                textures: arena.buffer(held), texture_count: held.count, given: arena.buffer(nodes), given_count: nodes.count, object: object, instance: instance, face: face, reserved: 0)
        }

        @unsafe private static func node(_ stage: String, at place: String?, holding rows: UnsafeRawPointer, size: Int, in arena: RecordArena) -> material_node {
            unsafe material_node(
                stage: arena.text(stage), place: place.map(arena.text), record: rows, standard: nil, size: size, controls: nil, control_count: 0, held: nil, held_count: 0, entries: nil,
                entry_count: 0, stated: nil, stated_count: 0, before: 0, second: 0)
        }
    }

    let library: MaterialLibrary
    private let handle: material_bake
    let turns = AsyncLock()
    let assessed = Mutex<(found: MaterialFindings, packing: TextureProfile.Packing?)?>(nil)
    public let domain: MaterialProgram.Domain

    public init(
        _ program: MaterialProgram, over domain: MaterialProgram.Domain, as instance: Instance? = nil, in environment: MaterialProgram.Environment? = nil, memory: Float = 0,
        pace: scheduling_pace = scheduling_pace.shared
    ) throws(RenderingError) {
        (library, self.domain) = (program.library, domain)
        unsafe handle = try program.lending(as: instance, in: environment) { [runtime = program.library.runtime] arena, given, surroundings throws(RenderingError) in
            let grid = try unsafe arena.value(domain.record(in: program.library, arena: arena))
            return try unsafe runtime.made { bake, error in unsafe runtime.bake_create(program.handle, given, grid, surroundings, memory, pace, bake, error) }
        }
    }

    deinit {
        unsafe library.runtime.bake_destroy(handle)
        extendLifetime(library)
    }

    // --- [PLANNING]

    public var cost: material_cost { withExtendedLifetime(self) { unsafe library.runtime.bake_cost_read(handle) } }

    @concurrent public func edit(to program: MaterialProgram, as instance: Instance? = nil, in environment: MaterialProgram.Environment? = nil) async throws(RenderingError) {
        try library.require(program.library)
        try await turns.withLock { () throws(RenderingError) in
            defer { extendLifetime(self) }
            assessed.withLock { held in held = nil }
            try program.lending(as: instance, in: environment) { _, given, surroundings throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.bake_edit(handle, program.handle, given, surroundings, error) }
            }
        }
    }

    // --- [WRITING]

    @concurrent public func measure(of rowMask: UInt64 = 0, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> material_measure {
        try await turns.reporting(progress) { report async throws(RenderingError) in try await measured(rowMask, reporting: report) }
    }

    @concurrent public func write(_ window: Window, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) {
        try await turns.reporting(progress) { report async throws(RenderingError) in try await written(window, reporting: report) }
    }

    @concurrent public func encode(_ window: Window, into commands: any MTLCommandBuffer) async throws(RenderingError) {
        try RenderingError.require(commands.device === library.device, .sameDevice)
        try await turns.withLock { () async throws(RenderingError) in try await written(window, into: commands) }
    }

    @concurrent public func maps(
        of rowMask: UInt64 = MaterialMaps.allRows, storage: MTLStorageMode = .private, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> MaterialMaps {
        try await turns.reporting(progress) { report async throws(RenderingError) in
            let measure = try await measured(rowMask, reporting: report?.part(0, of: 2))
            let cut = domain.isPartial ? material_property.coverage.rows : 0
            switch (measure.varying | cut) & rowMask {
            case 0: return MaterialMaps(uniform: measure.least, extent: SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel)
            case let varying:
                let rows = try texture(of: 0..<domain.height, rows: varying.nonzeroBitCount, storage: storage)
                try await written(Window(rows: rows, rowMask: varying), reporting: report?.part(1, of: 2))
                return MaterialMaps(rows: rows, texel: domain.placement.texel, rowMask: varying, uniform: measure.least)
            }
        }
    }

    func measured(_ rowMask: UInt64 = 0, reporting report: BakeProgress? = nil) async throws(RenderingError) -> material_measure {
        var measure = material_measure()
        try await library.runtime.advance(reporting: report) { parts, cancelled, share, error in unsafe library.runtime.bake_measure(handle, rowMask, parts, cancelled, share, &measure, error) }
        return measure
    }

    func written(_ window: Window, into commands: (any MTLCommandBuffer)? = nil, reporting report: BakeProgress? = nil) async throws(RenderingError) {
        let arena = RecordArena()
        defer { extendLifetime((self, window, arena, commands)) }
        var record = try unsafe window.record(in: library, arena: arena)
        switch commands {
        case let commands?: try unsafe library.runtime.settled { error in unsafe library.runtime.bake_write(handle, &record, commands, 0, nil, nil, error) }
        case nil: try await library.runtime.advance(reporting: report) { parts, cancelled, share, error in unsafe library.runtime.bake_write(handle, &record, nil, parts, cancelled, share, error) }
        }
    }

    // --- [COMPARING]

    @concurrent public func compare(
        to other: MaterialProgram, as instance: Instance? = nil, threshold: material_threshold? = nil, into difference: any MTLTexture, interval: Duration = .milliseconds(100),
        progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> material_difference {
        try library.require(other.library)
        return try await turns.reporting(progress) { report async throws(RenderingError) in
            let arena = RecordArena()
            defer { extendLifetime((self, other, instance, arena, difference)) }
            let (given, least, texture) = try unsafe (arena.lowered(instance, in: library), arena.stored(threshold), library.resident(difference))
            func compare(sharing share: AtomicCell<Double>?) async throws(RenderingError) -> material_difference {
                try await AtomicCell.stopping { cancelled throws(RenderingError) in
                    var found = material_difference()
                    @unsafe func run(_ progress: UnsafeMutablePointer<Double>?) throws(RenderingError) {
                        try unsafe library.runtime.settled { error in unsafe library.runtime.bake_compare(handle, other.handle, given, least, texture, cancelled, progress, &found, error) }
                    }
                    switch share {
                    case let share?: try share.withValue { cell throws(RenderingError) in try unsafe run(cell) }
                    case nil: try unsafe run(nil)
                    }
                    return found
                }
            }
            switch report {
            case nil: return try await compare(sharing: nil)
            case let report?:
                try RenderingError.require(interval > .zero, .parameters)
                let share = AtomicCell<Double>()
                async let _: Void = AsyncTimerSequence(interval: interval, clock: .continuous).forEach { _ in report(share.progress) }
                return try await compare(sharing: share)
            }
        }
    }

    // --- [STORAGE]

    func texture(of lines: Range<Int>, rows: Int? = nil, storage: MTLStorageMode = .shared) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.plane(.rgba32Float, over: SIMD2(domain.width, lines.count))
        (descriptor.textureType, descriptor.arrayLength, descriptor.storageMode) = (rows == nil ? .type2D : .type2DArray, rows ?? 1, storage)
        return try library.requiredDevice.texture(descriptor)
    }
}

extension MaterialBake.Instance: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        (one.object, one.instance, one.face, one.walls, one.given) == (other.object, other.instance, other.face, other.walls, other.given) && one.textures.elementsEqual(other.textures, by: ===)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

struct BakeProgress: Sendable {
    let sink: AsyncStream<Double>.Continuation
    private var start = 0.0
    private var length = 1.0

    init(_ sink: AsyncStream<Double>.Continuation) { self.sink = sink }

    func part(_ index: Int, of count: Int) -> Self {
        var part = self
        part.length /= Double(count)
        part.start += Double(index) * part.length
        return part
    }

    func callAsFunction(_ share: Double) {
        let progress = start + length * share
        _ = (0..<1).contains(progress) ? sink.yield(progress) : nil
    }
}

extension AsyncLock where Key == Never {
    func reporting<Value: Sendable>(_ progress: (@Sendable (Double) async -> Void)?, _ work: (BakeProgress?) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        switch progress {
        case nil: return try await withLock { () async throws(RenderingError) in try await work(nil) }
        case let progress?:
            let (updates, sink) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let rising = updates.prefix { _ in !Task.isCancelled }.reductions { most, share in max(most, share) }.removeDuplicates()
            async let observer: Void = rising.forEach { share in await progress(share) }
            let result = await Result { () async throws(RenderingError) in try await withLock { () async throws(RenderingError) in try await work(BakeProgress(sink)) } }
            sink.finish()
            await observer
            let value = try result.get()
            await progress(1)
            return value
        }
    }
}

extension material_interface {
    @safe func advance(
        reporting report: BakeProgress?, _ step: (UInt32, UnsafePointer<UInt32>, UnsafeMutablePointer<Double>, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status
    ) async throws(RenderingError) {
        try await AtomicCell.stopping { cancelled throws(RenderingError) in
            func next() throws(RenderingError) -> Double? {
                var share = 0.0
                try unsafe settled { error in unsafe step(report == nil ? 0 : 1, cancelled, &share, error) }
                return share < 1 ? share : nil
            }
            while let share = try next() { report?(share) }
            report?(1)
        }
    }
}
