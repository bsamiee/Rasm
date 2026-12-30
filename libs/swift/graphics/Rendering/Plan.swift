internal import Algorithms
internal import Containers
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension Pass {
    @safe public struct Plan: Sendable {
        @MemberwiseInit(.package) package struct Role: RawRepresentable, Hashable, Sendable {
            package let rawValue: UInt32

            package init(_ role: some RawRepresentable<UInt32>, offset: UInt32 = 0) { rawValue = role.rawValue + offset }

            package static func numbered<Key: RawRepresentable<UInt32> & Hashable, Value>(_ given: [Key: Value]) -> [Self: Value] {
                Dictionary(uniqueKeysWithValues: given.map { key, value in (Self(key), value) })
            }
        }

        public enum Resource: Sendable {
            case texture(any MTLTexture, version: UInt64? = nil)
            case buffer(any MTLBuffer, offset: Int = 0, version: UInt64? = nil, accesses: [PassResourceUsage]? = nil)
            case bytes([UInt8], version: UInt64? = nil, accesses: [PassResourceUsage]? = nil)
            case expected

            public static func array<Element: BitwiseCopyable>(_ values: [Element], version: UInt64? = nil, accesses: [PassResourceUsage]? = nil) -> Self {
                values.withUnsafeBytes { bytes in unsafe .bytes(Array(bytes), version: version, accesses: accesses) }
            }

            public var texture: (any MTLTexture)? {
                switch self {
                case .texture(let texture, _): texture
                case .buffer, .bytes, .expected: nil
                }
            }

            public var buffer: (any MTLBuffer)? { placement?.buffer }

            var placement: (buffer: any MTLBuffer, offset: Int, accesses: [PassResourceUsage]?)? {
                switch self {
                case .buffer(let buffer, let offset, _, let accesses): (buffer, offset, accesses)
                case .texture, .bytes, .expected: nil
                }
            }

            var allocation: (any MTLResource)? {
                switch self {
                case .texture(let texture, _): texture
                case .buffer(let buffer, _, _, _): buffer
                case .bytes, .expected: nil
                }
            }

            fileprivate init?(_ allocation: any MTLAllocation) {
                switch allocation {
                case let texture as any MTLTexture: self = .texture(texture)
                case let buffer as any MTLBuffer: self = .buffer(buffer)
                default: return nil
                }
            }

            var version: UInt64? {
                switch self {
                case .texture(_, let version), .buffer(_, _, let version, _), .bytes(_, let version, _): version
                case .expected: nil
                }
            }
        }

        public struct Results: Sendable {
            let resources: [UInt32: Resource]

            public subscript(role: some RawRepresentable<UInt32>) -> Resource? { resources[role.rawValue] }
        }

        @MemberwiseInit(.public) public struct Past: Equatable, Sendable {
            public var pictures: Int?
            public var carried: UInt64 = 0
        }

        public final class Stream: Sendable {
            struct Pair: Sendable {
                struct Place: Sendable {
                    let role: UInt32
                    let content: PlanContent
                    let identity: UInt64
                    let resource: Resource
                    var isWritten = false
                }

                var places: [Place?] = [nil, nil]
                var current: Int?

                var held: Place? { current.flatMap { places[$0] }.flatMap { $0.isWritten ? $0 : nil } }
                var next: Int { 1 - (current ?? 0) }

                func holds(_ stated: PlanResource) -> Bool { held.map { $0.identity == stated.identity && $0.content.serves(stated.content) } ?? false }

                func place(for stated: PlanResource, at index: Int, reusing given: Resource? = nil, on device: any MTLDevice) throws(RenderingError) -> Place {
                    let known = places[index].flatMap { $0.content == stated.content ? $0 : nil }
                    let (resource, isWritten) =
                        switch (known, given) {
                        case (let known?, _): (known.resource, known.isWritten)
                        case (nil, let given?): (given, true)
                        case (nil, nil): (try stated.content.made(on: device, label: String(stated.role)), false)
                        }
                    return Place(role: stated.role, content: stated.content, identity: stated.identity, resource: resource, isWritten: isWritten)
                }

                func advanced(for stated: PlanResource, on device: any MTLDevice) throws(RenderingError) -> Self {
                    var pair = self
                    pair.places[next] = try place(for: stated, at: next, on: device)
                    pair.places[next]?.isWritten = true
                    pair.current = next
                    return pair
                }

                func standing(at step: Int?) -> Self {
                    var pair = self
                    pair.current = step.map { step in step == 0 ? nil : step & 1 } ?? current
                    return pair
                }
            }

            public struct Snapshot: Sendable {
                fileprivate let pairs: [UInt32: Pair]

                public func states(of role: some RawRepresentable<UInt32>, at step: Int? = nil) -> (before: Resource?, current: Resource?) {
                    let pair = pairs.values.first { pair in pair.places.contains { $0?.role == role.rawValue } }
                    let current = step.map { $0.isMultiple(of: 2) ? 1 : 0 } ?? pair?.current
                    return (step == 0 ? nil : current.flatMap { pair?.places[1 - $0]?.resource }, current.flatMap { pair?.places[$0]?.resource })
                }
            }

            private let kept = Mutex<(revision: UInt64, pairs: [UInt32: Pair])>((0, [:]))

            public init() {}

            public var allocations: [any MTLAllocation] {
                kept.withLock { kept in kept.pairs.sorted { left, right in left.key < right.key }.flatMap { _, pair in pair.places.compactMap { $0?.resource.allocation } } }
            }

            public var submitted: Snapshot { kept.withLock { Snapshot(pairs: $0.pairs) } }

            public func recorded(in graph: borrowing PassGraph) -> Snapshot { Snapshot(pairs: graph.plans.pairs(of: self, in: graph.history)) }

            public func removeAll() { kept.withLock { $0.pairs = [:] } }

            public func allocate(_ plan: Plan, on device: any MTLDevice, reusing allocations: [any MTLAllocation] = []) throws(RenderingError) {
                let stated = try plan.asked(following: [:]).resources.filter { $0.source == .next }
                let available = Dictionary(grouping: allocations.compactMap(Resource.init)) { $0.allocation?.label }
                try kept.withLock { kept throws(RenderingError) in
                    var pairs = kept.pairs
                    _ = try stated.map { next throws(RenderingError) in
                        var pair = pairs[next.pair] ?? Pair()
                        let given = available[String(next.role)]?.filter(next.content.matches) ?? []
                        pair.places = try pair.places.indices.map { index throws(RenderingError) in
                            try pair.place(for: next, at: index, reusing: given.count == pair.places.count ? given[index] : nil, on: device)
                        }
                        pairs[next.pair] = pair
                    }
                    kept.pairs = pairs
                }
            }

            fileprivate func pairs(in revision: UInt64) -> [UInt32: Pair] { kept.withLock { kept in kept.revision == revision ? kept.pairs : kept.pairs.mapValues { $0.standing(at: 0) } } }

            fileprivate func keep(_ pairs: [UInt32: Pair], in revision: UInt64) { kept.withLock { $0 = (revision, pairs) } }
        }

        let stream: Stream?
        let step: Int?
        private let size: SIMD2<Int>
        let reading: [UInt32: Resource]
        let writing: [UInt32: Resource]
        let making: Set<UInt32>
        let library: Library?
        let reaching: [any MTLResource]
        private let ask: @Sendable (UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int

        @safe public init<Role: RawRepresentable<UInt32> & Hashable>(
            size: SIMD2<Int>? = nil, reading: [Role: Resource?] = [:], writing: [Role: Resource] = [:], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil, library: Library? = nil,
            reaching: [any MTLResource] = [], asking ask: @escaping @Sendable (UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int
        ) {
            let read = Dictionary(uniqueKeysWithValues: reading.compactMap { role, resource in resource.map { (role.rawValue, $0) } })
            let written = Dictionary(uniqueKeysWithValues: writing.map { role, resource in (role.rawValue, resource) })
            let picture = [written, read].firstNonNil { bound in bound.compactMapValues(\.texture).min { left, right in left.key < right.key }?.value }
            self.size = size ?? picture.map { SIMD2($0.width, $0.height) } ?? .zero
            (self.reading, self.writing, self.making) = (read, written, Set(making.map(\.rawValue)))
            (self.stream, self.step, self.library, self.reaching) = (stream, step, library, reaching)
            unsafe self.ask = unsafe ask
        }

        @safe public init<Record: BitwiseCopyable & Sendable, Role: RawRepresentable<UInt32> & Hashable>(
            _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
            _ record: Record, size: SIMD2<Int>? = nil, reading: [Role: Resource?] = [:], writing: [Role: Resource] = [:], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil,
            library: Library? = nil, reaching: [any MTLResource] = []
        ) {
            self.init(size: size, reading: reading, writing: writing, making: making, stream: stream, step: step, library: library, reaching: reaching) { request, storage, bytes, refusal in
                withUnsafePointer(to: record) { record in unsafe planner(record, request, storage, bytes, refusal) }
            }
        }

        @unsafe package init<Record, Role: RawRepresentable<UInt32> & Hashable>(
            _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
            size: SIMD2<Int>? = nil, reading: [Role: Resource?] = [:], writing: [Role: Resource] = [:], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil, library: Library? = nil,
            reaching: [any MTLResource] = [], record: @escaping @Sendable (RecordArena) -> Record
        ) {
            self.init(size: size, reading: reading, writing: writing, making: making, stream: stream, step: step, library: library, reaching: reaching) { request, storage, bytes, refusal in
                RecordArena.with { arena in withUnsafePointer(to: record(arena)) { record in unsafe planner(record, request, storage, bytes, refusal) } }
            }
        }

        private func requested(keeping pairs: UInt64) -> scheduling_request {
            scheduling_request(width: UInt32(clamping: size.x), height: UInt32(clamping: size.y), kept: pairs, held: reading.keys.bits, wanted: making.union(writing.keys).bits)
        }

        public var past: Past {
            get throws(RenderingError) {
                try unsafe PlanStorage().answered(requested(keeping: .max), by: ask).read { stated in unsafe Past(pictures: stated.earlier == 0 ? nil : Int(stated.earlier), carried: stated.carried) }
            }
        }

        public var kept: [UInt64] { get throws(RenderingError) { try asked(following: [:]).resources.filter { stated in stated.source == .next }.map(\.identity) } }

        func asked(following pairs: [UInt32: Stream.Pair]) throws(RenderingError) -> PlanStorage {
            var request = requested(keeping: pairs.filter { $1.held != nil }.keys.bits)
            let first = try unsafe PlanStorage().answered(request, by: ask)
            let lost = first.resources.filter { stated in stated.source == .previous && pairs[stated.pair]?.holds(stated) != true }.map(\.pair).bits
            switch lost {
            case 0: return first
            default:
                request.kept &= ~lost
                return try unsafe first.answered(request, by: ask)
            }
        }
    }
}

// --- [KEPT]

final class VolumePages: Sendable {
    private static let volumes = Mutex(NSMapTable<AnyObject, VolumePages>.weakToStrongObjects())
    let heap: any MTLHeap
    private let operations: Mutex<[MTL4UpdateSparseTextureMappingOperation]>

    init(on texture: any MTLTexture, regions: [scheduling_region], pageSize: MTLSparsePageSize) throws(RenderingError) {
        let device = texture.device
        let tile = device.sparseTileSize(textureType: texture.textureType, pixelFormat: texture.pixelFormat, sampleCount: texture.sampleCount, sparsePageSize: pageSize)
        var rows: [MTL4UpdateSparseTextureMappingOperation] = []
        let count = regions.withUnsafeBufferPointer { boxes in
            unsafe boxes.baseAddress.map { first in
                withUnsafeMutablePointer(to: &rows) { output in
                    unsafe scheduling_tiles(
                        first, boxes.count, tile.width, tile.height, tile.depth,
                        { context, x, y, z, width, offset in
                            let row = MTL4UpdateSparseTextureMappingOperation(mode: .map, textureRegion: MTLRegionMake3D(x, y, z, width, 1, 1), textureLevel: 0, textureSlice: 0, heapOffset: offset)
                            unsafe context.assumingMemoryBound(to: [MTL4UpdateSparseTextureMappingOperation].self).pointee.append(row)
                        }, output)
                }
            } ?? 0
        }
        operations = Mutex(rows)
        let pages = MTLHeapDescriptor()
        (pages.type, pages.storageMode, pages.maxCompatiblePlacementSparsePageSize) = (.placement, texture.storageMode, pageSize)
        pages.size = count * device.sparseTileSizeInBytes(sparsePageSize: pageSize)
        switch device.makeHeap(descriptor: pages) {
        case let made?: heap = made
        case nil: throw .unavailable(.heap(bytes: pages.size))
        }
        Self.volumes.withLock { $0.setObject(self, forKey: texture) }
    }

    static func of(_ texture: any MTLTexture) -> VolumePages? { texture.textureType == .type3D ? volumes.withLock { $0.object(forKey: texture) } : nil }

    func map(_ texture: any MTLTexture, on queue: any MTL4CommandQueue) {
        operations.withLock { rows in
            switch rows.isEmpty {
            case true: ()
            case false:
                queue.updateMappings(texture: texture, heap: heap, operations: rows)
                rows.removeAll()
            }
        }
    }
}

struct PlanChanges: Sendable {
    var mappings: [ObjectIdentifier: (any MTLTexture, VolumePages)]
    var finished: [@Sendable () -> Void] = []
    private var streams: [ObjectIdentifier: (stream: Pass.Plan.Stream, pairs: [UInt32: Pass.Plan.Stream.Pair])] = [:]
    var prepared: [PreparedResources.Key: Pass.Plan.Resource] = [:]

    init(mappingsFrom plan: Self? = nil) { mappings = plan?.mappings ?? [:] }

    var follows: Bool { !streams.isEmpty }

    fileprivate func pairs(of stream: Pass.Plan.Stream, in history: FrameHistory) -> [UInt32: Pass.Plan.Stream.Pair] { streams[ObjectIdentifier(stream)]?.pairs ?? stream.pairs(in: history.revision) }

    func pairs(of plan: Pass.Plan, in history: FrameHistory) -> [UInt32: Pass.Plan.Stream.Pair] {
        plan.stream.map { stream in pairs(of: stream, in: history).mapValues { $0.standing(at: plan.step) } } ?? [:]
    }

    mutating func keep(_ pairs: [UInt32: Pass.Plan.Stream.Pair], on stream: Pass.Plan.Stream?) { stream.map { stream in streams[ObjectIdentifier(stream)] = (stream, pairs) } }

    func commit(in history: FrameHistory) {
        streams.values.forEach { changed in changed.stream.keep(changed.pairs, in: history.revision) }
        history.prepared.begin(prepared)
    }

    func finish(in history: FrameHistory) {
        history.prepared.finish(prepared)
        finished.forEach { $0() }
    }
}

final class PreparedResources: Sendable {
    struct Key: Hashable, Sendable {
        let identity: UInt64
        let versions: [UInt64]
    }

    private static let finished = Mutex<[ObjectIdentifier: BoundedCache<Key, Pass.Plan.Resource>]>([:])

    private let device: ObjectIdentifier
    private let bytes: Int
    private let running = Mutex<[Key: Pass.Plan.Resource]>([:])

    init(device: any MTLDevice) {
        self.device = ObjectIdentifier(device)
        bytes = Int(clamping: device.recommendedMaxWorkingSetSize / 8)
    }

    subscript(key: Key) -> Pass.Plan.Resource? { running.withLock { $0[key] } ?? Self.finished.withLock { [device] in $0[device]?[key] } }

    fileprivate func begin(_ made: [Key: Pass.Plan.Resource]) { running.withLock { $0.merge(made) { _, made in made } } }

    fileprivate func finish(_ made: [Key: Pass.Plan.Resource]) {
        Self.finished.withLock { [device, bytes] finished in
            var held = finished[device] ?? BoundedCache(costLimit: bytes) { _, resource in (resource.allocation?.allocatedSize ?? 0, false) }
            made.forEach { key, resource in held.insert(resource, forKey: key) }
            finished[device] = held
        }
        running.withLock { running in made.keys.forEach { running[$0] = nil } }
    }

    func cancel() { running.withLock { $0 = [:] } }

    func removeAll() { Self.finished.withLock { [device] in $0[device] = nil } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PlanContent {
    func made(on device: any MTLDevice, label: String? = nil) throws(RenderingError) -> Pass.Plan.Resource {
        switch kind {
        case .buffer: return .buffer(try device.buffer(of: UInt8.self, count: bytes, options: .storageModeShared, label: label), accesses: [])
        case .plane, .planes, .volume:
            let descriptor = try descriptor(regions.isEmpty ? .kept : [.shaderRead, .shaderWrite])
            let texture = try device.texture(descriptor, label: label)
            _ = regions.isEmpty ? nil : try VolumePages(on: texture, regions: regions, pageSize: descriptor.placementSparsePageSize)
            return .texture(texture)
        }
    }

    fileprivate func matches(_ resource: Pass.Plan.Resource) -> Bool {
        regions.isEmpty && fits(resource, isWritten: true)
            && (resource.texture.map { texture in VolumePages.of(texture) == nil && texture.pixelFormat == format && texture.mipmapLevelCount == levels } ?? (resource.buffer?.length == bytes))
    }

    func fits(_ resource: Pass.Plan.Resource, isWritten: Bool) -> Bool {
        switch (kind, resource) {
        case (.buffer, .buffer(let buffer, let offset, _, _)): return 0...buffer.length ~= offset && buffer.length - offset >= bytes
        case (.plane, .texture(let texture, _)), (.planes, .texture(let texture, _)), (.volume, .texture(let texture, _)):
            let isFilled = SIMD3(texture.width, texture.height, max(texture.depth, texture.arrayLength)) == extent.replacing(with: 1, where: extent .== 0) && texture.mipmapLevelCount >= levels
            return texture.textureType == type && (!isWritten || isFilled)
        default: return false
        }
    }
}

extension Dictionary where Key: RawRepresentable<UInt32>, Value == Pass.Plan.Resource? {
    public static func expected(_ roles: some Sequence<Key>) -> Self { Dictionary(roles.map { role in (role, Pass.Plan.Resource?.some(.expected)) }) { first, _ in first } }
}

extension MTLTextureUsage { static let kept: Self = [.shaderRead, .shaderWrite, .renderTarget] }

extension Pass {
    static func copy(from source: Plan.Resource, to target: Plan.Resource, bytes: Int) -> Self? {
        switch (source, target) {
        case (.texture(let source, _), .texture(let target, _)): .copy(from: source, to: target)
        case (.buffer(let source, let start, _, _), .buffer(let target, let offset, _, _)): .copy(from: source, to: target, size: bytes, sourceOffset: start, targetOffset: offset)
        default: nil
        }
    }
}

extension Sequence<UInt32> { fileprivate var bits: UInt64 { reduce(0) { bits, place in bits | 1 << UInt64(place) } } }
