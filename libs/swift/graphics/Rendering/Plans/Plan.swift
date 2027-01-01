internal import Algorithms
internal import Concurrency
internal import Containers
internal import Encoding
internal import Host
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension Pass {
    @safe public struct Plan: Sendable {
        @MemberwiseInit(.package) package struct Role: RawRepresentable, Hashable, Sendable {
            package let rawValue: UInt32

            package init(_ role: some RawRepresentable<UInt32>) { rawValue = role.rawValue }

            package init(_ role: some RawRepresentable<UInt32>, offset: Int) throws(RenderingError) {
                try RenderingError.require(offset >= 0 && offset < UInt64.bitWidth - Int(role.rawValue), .parameters)
                rawValue = role.rawValue + UInt32(offset)
            }

            package static func numbered<Key: RawRepresentable<UInt32> & Hashable, Value>(_ given: [Key: Value]) -> [Self: Value] {
                Dictionary(uniqueKeysWithValues: given.map { key, value in (Self(key), value) })
            }
        }

        public enum Resource: Sendable {
            case texture(any MTLTexture, version: UInt64? = nil)
            case destination(format: MTLPixelFormat)
            case buffer(any MTLBuffer, offset: Int = 0, length: Int? = nil, version: UInt64? = nil, accesses: [PassResourceUsage]? = nil)
            case bytes([UInt8], version: UInt64? = nil, accesses: [PassResourceUsage]? = nil)
            case expected

            init?(_ allocation: any MTLAllocation) {
                switch allocation {
                case let texture as any MTLTexture: self = .texture(texture)
                case let buffer as any MTLBuffer: self = .buffer(buffer)
                default: return nil
                }
            }

            fileprivate var parts:
                (texture: (any MTLTexture)?, placement: (buffer: any MTLBuffer, offset: Int, length: Int?)?, bytes: [UInt8]?, version: UInt64?, accesses: [PassResourceUsage]?, format: MTLPixelFormat?)
            {
                switch self {
                case .texture(let texture, let version): (texture, nil, nil, version, nil, nil)
                case .buffer(let buffer, let offset, let length, let version, let accesses): (nil, (buffer, offset, length), nil, version, accesses, nil)
                case .bytes(let bytes, let version, let accesses): (nil, nil, bytes, version, accesses, nil)
                case .destination(let format): (nil, nil, nil, nil, nil, format)
                case .expected: (nil, nil, nil, nil, nil, nil)
                }
            }

            public var texture: (any MTLTexture)? { parts.texture }
            public var buffer: (any MTLBuffer)? { parts.placement?.buffer }
            var placement: (buffer: any MTLBuffer, bytes: Range<Int>)? {
                get throws(RenderingError) { try parts.placement.map { place throws(RenderingError) in (place.buffer, try place.buffer.region(offset: place.offset, length: place.length)) } }
            }
            var accesses: [PassResourceUsage]? { parts.accesses }
            var format: MTLPixelFormat? { parts.format ?? texture?.pixelFormat }
            var allocation: (any MTLResource)? { texture.map { texture in texture as any MTLResource } ?? buffer }

            public static func array<Element: BitwiseCopyable>(_ values: [Element], version: UInt64? = nil, accesses: [PassResourceUsage]? = nil) -> Self {
                values.withUnsafeBytes { bytes in unsafe .bytes(Array(bytes), version: version, accesses: accesses) }
            }
        }

        public struct Results: Sendable {
            let resources: [UInt32: Resource]

            public subscript(role: some RawRepresentable<UInt32>) -> Resource? { resources[role.rawValue] }

            @unsafe package func rows<Row: BitwiseCopyable>(of type: Row.Type, for role: some RawRepresentable<UInt32>, in rows: Range<Int>? = nil) throws(RenderingError) -> [Row] {
                let region = try rowRegion(of: type, for: role, in: rows)
                return try unsafe region.buffer.rows(of: type, offset: region.offset, count: region.count)
            }

            @unsafe package func withRows<Row: BitwiseCopyable, Value: ~Copyable>(
                of type: Row.Type, for role: some RawRepresentable<UInt32>, in rows: Range<Int>? = nil, _ read: (Span<Row>) throws(RenderingError) -> Value
            ) throws(RenderingError) -> Value {
                let region = try rowRegion(of: type, for: role, in: rows)
                return try unsafe region.buffer.withRows(of: type, offset: region.offset, count: region.count, read)
            }

            private func rowRegion<Row: BitwiseCopyable>(
                of _: Row.Type, for role: some RawRepresentable<UInt32>, in rows: Range<Int>?
            ) throws(RenderingError) -> (buffer: any MTLBuffer, offset: Int, count: Int) {
                let (buffer, bytes) = try RenderingError.require(self[role]?.placement, or: .unavailable(.plan))
                let stride = MemoryLayout<Row>.stride
                let selected = rows ?? 0..<(bytes.count / stride)
                try RenderingError.require((rows != nil || bytes.count.isMultiple(of: stride)) && selected.lowerBound >= 0 && selected.upperBound <= bytes.count / stride, .region)
                return (buffer, bytes.lowerBound + selected.lowerBound * stride, selected.count)
            }
        }

        @MemberwiseInit(.public) public struct Past: Equatable, Sendable {
            public var pictures: Int?
            public var carried: UInt64 = 0
        }

        public final class Stream: Sendable {
            final class Write: Sendable { let isHeld = Atomic(true) }

            struct Place: Sendable {
                let state: PlanResource.State
                let resource: Resource
                var write: Write?

                var held: Self? { write?.isHeld.load(ordering: .acquiring) == true ? self : nil }

                func isLocal(to device: any MTLDevice) -> Bool { resource.allocation?.device === device }
            }

            struct Pair: Sendable {
                var places: [2 of Place?] = [nil, nil]
                var current: Int?
                var revision: UInt64 = 0

                func held(at side: Int? = nil) -> (side: Int, place: Place)? { (side ?? current).flatMap { index in places[index]?.held.map { place in (index, place) } } }

                func content(serving next: PlanResource, on device: any MTLDevice) -> Resource? {
                    held().flatMap { _, place in place.state.serves(next.state) && place.isLocal(to: device) ? place.resource : nil }
                }

                func standing(at step: Int?) -> Self { Self(places: places, current: step.map { step in step == 0 ? nil : step & 1 } ?? current, revision: revision) }

                func standing(in revision: UInt64) -> Self {
                    self.revision == revision ? self : Self(places: .init { side in places[side].map { place in Place(state: place.state, resource: place.resource) } }, revision: revision)
                }

                func place(for next: PlanResource, at side: Int, on device: any MTLDevice, reusing offered: Resource? = nil) throws(RenderingError) -> Place {
                    switch (places[side], offered) {
                    case (let known?, _) where known.state == next.state && known.isLocal(to: device): known
                    case (_, let offered?) where next.content.matches(offered, on: device): Place(state: next.state, resource: offered)
                    case (_, _): Place(state: next.state, resource: try next.content.made(on: device, usage: next.content.streamUsage))
                    }
                }
            }

            fileprivate struct State {
                var pairs: [UInt32: Pair] = [:]
                var revision: UInt64 = 0
                var generation: UInt64 = 0
                var claim: StreamClaim?

                mutating func publish(_ snapshot: Snapshot) {
                    let written = generation == snapshot.generation ? snapshot.written : []
                    written.forEach { number in pairs[number] = snapshot.pairs[number] }
                    (generation, revision, claim) = (generation + 1, snapshot.revision, nil)
                }
            }

            public struct Snapshot: Sendable {
                fileprivate let stream: Stream
                fileprivate let generation: UInt64
                fileprivate let revision: UInt64
                private(set) var pairs: [UInt32: Pair]
                fileprivate private(set) var written: Set<UInt32> = []
                fileprivate private(set) var replaced: [Write] = []
                fileprivate private(set) var created: [Write] = []

                fileprivate init(_ stream: Stream, at revision: UInt64? = nil) {
                    let (pairs, generation, submitted) = stream.state.withLock { state in (state.pairs, state.generation, state.revision) }
                    let selected = revision ?? submitted
                    (self.stream, self.generation, self.revision) = (stream, generation, selected)
                    self.pairs = pairs.mapValues { pair in pair.standing(in: selected) }
                }

                package var allocations: [any MTLAllocation] {
                    pairs.sorted { first, second in first.key < second.key }.flatMap { _, pair in pair.places.indices.compactMap { side in pair.places[side]?.resource.allocation } }
                }

                public func states(of role: some RawRepresentable<UInt32>, at step: Int? = nil) -> (before: Resource?, current: Resource?) {
                    let side = step.map { step in 1 - (step & 1) }
                    let candidates = pairs.lazy.compactMap { number, pair -> (number: UInt32, now: Place, past: Place?)? in
                        switch pair.held(at: side) {
                        case (let index, let now)? where now.state.role == role.rawValue: (number, now, pair.places[1 - index])
                        case .some, nil: nil
                        }
                    }
                    let found = candidates.min { first, second in first.number < second.number }
                    let continues = step != 0 && found?.past?.state == found?.now.state
                    return (continues ? found?.past?.held?.resource : nil, found?.now.held?.resource)
                }

                mutating func advance(_ resource: PlanResource, from pair: Pair, on device: any MTLDevice) throws(RenderingError) -> Resource {
                    let side = 1 - (pair.current ?? 0)
                    var (next, place) = (pair, try pair.place(for: resource, at: side, on: device))
                    let write = Write()
                    place.write.map { replaced.append($0) }
                    created.append(write)
                    place.write = write
                    (next.places[side], next.current, next.revision) = (place, side, revision)
                    pairs[resource.pair] = next
                    written.insert(resource.pair)
                    return place.resource
                }
            }

            fileprivate let state: Mutex<State>

            public init() { state = Mutex(State()) }
            package init(continuing snapshot: Snapshot) { state = Mutex(State(pairs: snapshot.pairs, revision: snapshot.revision)) }

            public var allocations: [any MTLAllocation] { submitted.allocations }
            public var submitted: Snapshot { Snapshot(self) }

            public func recorded(in graph: borrowing PassGraph) -> Snapshot { graph.plans.snapshot(of: self) }

            public func allocate(_ plan: Plan, on device: any MTLDevice, reusing allocations: [any MTLAllocation] = []) throws(RenderingError) {
                let earlier = submitted
                let made = try plan.keptResources.sorted { first, second in first.pair < second.pair }.enumerated().map { index, next throws(RenderingError) -> (UInt32, Pair) in
                    var pair = earlier.pairs[next.pair] ?? Pair()
                    pair.places = try .init { side throws(RenderingError) in
                        try pair.place(for: next, at: side, on: device, reusing: allocations.dropFirst(index * pair.places.count + side).first.flatMap(Resource.init))
                    }
                    pair.current = pair.held()?.side
                    return (next.pair, pair)
                }
                let pairs = Dictionary(uniqueKeysWithValues: made)
                let isKept =
                    pairs.count == earlier.pairs.count
                    && pairs.allSatisfy { number, pair in
                        let previous = earlier.pairs[number]
                        return pair.places.indices.allSatisfy { side in
                            let (next, old) = (pair.places[side], previous?.places[side])
                            return next?.state == old?.state && next?.resource.allocation === old?.resource.allocation
                        }
                    }
                try state.withLock { state throws(RenderingError) in
                    try RenderingError.require(isKept || state.generation == earlier.generation, .cancelled)
                    (state.pairs, state.generation) = isKept ? (state.pairs, state.generation) : (pairs, state.generation + 1)
                }
            }

            public func removeAll() {
                let retired = state.withLock { state in
                    let retired = state.pairs
                    (state.pairs, state.generation) = ([:], state.generation + 1)
                    return retired
                }
                extendLifetime(retired)
            }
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
            let read = Dictionary(uniqueKeysWithValues: reading.compactMap { role, resource in resource.map { resource in (role.rawValue, resource) } })
            let written = Dictionary(uniqueKeysWithValues: writing.map { role, resource in (role.rawValue, resource) })
            self.size =
                size ?? [written, read].firstNonNil { bound in bound.lazy.filter { _, resource in resource.texture != nil }.min { left, right in left.key < right.key }?.value.texture?.extent }
                ?? .zero
            (self.reading, self.writing, self.making) = (read, written, Set(making.map(\.rawValue)))
            (self.stream, self.step, self.library) = (stream, step, library)
            self.reaching = reaching.uniqued(on: ObjectIdentifier.init)
            unsafe self.ask = unsafe ask
        }

        @safe public init<Record: BitwiseCopyable & Sendable, Role: RawRepresentable<UInt32> & Hashable>(
            _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
            _ record: Record, size: SIMD2<Int>? = nil, reading: [Role: Resource?] = [:], writing: [Role: Resource] = [:], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil,
            library: Library? = nil, reaching: [any MTLResource] = []
        ) { unsafe self.init(planner, size: size, reading: reading, writing: writing, making: making, stream: stream, step: step, library: library, reaching: reaching) { _ in record } }

        @unsafe package init<Record, Role: RawRepresentable<UInt32> & Hashable>(
            _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
            size: SIMD2<Int>? = nil, reading: [Role: Resource?] = [:], writing: [Role: Resource] = [:], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil, library: Library? = nil,
            reaching: [any MTLResource] = [], record: @escaping @Sendable (RecordArena) -> Record
        ) {
            self.init(size: size, reading: reading, writing: writing, making: making, stream: stream, step: step, library: library, reaching: reaching) { request, storage, bytes, refusal in
                RecordArena.with { arena in withUnsafePointer(to: record(arena)) { record in unsafe planner(record, request, storage, bytes, refusal) } }
            }
        }

        public var past: Past {
            get throws(RenderingError) {
                var storage = PlanStorage()
                return try unsafe storage.read(requested(keeping: .max), by: ask) { stated in unsafe Past(pictures: stated.earlier == 0 ? nil : Int(stated.earlier), carried: stated.carried) }
            }
        }

        public var kept: [UInt64] { get throws(RenderingError) { try keptResources.map(\.identity) } }

        public var reach: PictureWindows.Reach {
            get throws(RenderingError) {
                var storage = PlanStorage()
                return try unsafe asked(using: &storage) { stated, _ in
                    let around = unsafe SIMD2(Int(stated.reach.0), Int(stated.reach.1))
                    return PictureWindows.Reach(margin: around.min() == 0 ? nil : around &- 1, step: unsafe Int(stated.step))
                }
            }
        }

        fileprivate var keptResources: [PlanResource] {
            get throws(RenderingError) {
                var storage = PlanStorage()
                return try unsafe asked(using: &storage) { _, resources in resources.filter { resource in resource.source == .next } }
            }
        }

        private func requested(keeping pairs: UInt64) throws(RenderingError) -> scheduling_request {
            let sides = [size.x, size.y].compactMap { side in UInt32(exactly: side) }
            try RenderingError.require(sides.count == 2, .parameters)
            return try scheduling_request(width: sides[0], height: sides[1], kept: pairs, held: reading.keys.bits, wanted: making.union(writing.keys).bits)
        }

        @unsafe func asked<Value>(
            using storage: inout PlanStorage, following pairs: [UInt32: Stream.Pair] = [:], keeping mask: UInt64 = .max, on device: (any MTLDevice)? = nil,
            _ body: (scheduling_plan, [PlanResource]) throws(RenderingError) -> Value
        ) throws(RenderingError) -> Value {
            let held = try pairs.lazy.filter { _, pair in pair.held() != nil }.map(\.key).bits & mask
            let (answer, lost) = try unsafe storage.read(requested(keeping: held), by: ask) { stated throws(RenderingError) -> (Value?, UInt64) in
                let resources = try unsafe PlanResource.resources(of: stated, writing: writing)
                let lost = try resources.lazy.filter { resource in resource.source == .previous && device.flatMap { device in pairs[resource.pair]?.content(serving: resource, on: device) } == nil }
                    .map(\.pair).bits
                try RenderingError.require(lost & ~held == 0, .requiredInput)
                return (try lost == 0 ? unsafe body(stated, resources) : nil, lost)
            }
            return try answer.value { () throws(RenderingError) in try unsafe asked(using: &storage, following: pairs, keeping: held & ~lost, on: device, body) }
        }

        package func run(label: String, on ring: FrameRing) async throws(RenderingError) -> Results {
            let accepted = Deferred<Results, RenderingError>()
            let ticket = try await ring.submit(label: label) { graph throws(RenderingError) in
                let results = try graph.encode(self)
                graph.onSubmission(of: accepted) { accepted.resolve(results) }
            }
            _ = try await ticket.completion()
            return try (accepted.result ?? .failure(.unavailable(.plan))).get()
        }
    }
}

struct PlanStorage: ~Copyable, Sendable {
    private var words: [SIMD16<UInt8>] = []

    @unsafe mutating func read<Value>(
        _ request: scheduling_request, by ask: (UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
        _ body: (scheduling_plan) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let stride = MemoryLayout<SIMD16<UInt8>>.stride
        let room = words.count * stride
        let needed = try words.withUnsafeMutableBufferPointer { words throws(RenderingError) in
            try withUnsafePointer(to: request) { request throws(RenderingError) in
                try unsafe RenderingError.written { refusal in unsafe ask(request, room == 0 ? nil : UnsafeMutableRawPointer(words.baseAddress), room, refusal) }
            }
        }
        switch needed {
        case ...room: return try words.withUnsafeBufferPointer { words throws(RenderingError) in try unsafe body(UnsafeRawBufferPointer(words).load(as: scheduling_plan.self)) }
        default:
            words = Array(repeating: .zero, count: (needed + stride - 1) / stride)
            return try unsafe read(request, by: ask, body)
        }
    }
}

final class StreamClaim: Sendable {
    enum Part: UInt8, AtomicRepresentable { case active, abandoned, retired }

    fileprivate let released = Deferred<Void, RenderingError>()
    fileprivate let part = Atomic(Part.active)

    fileprivate func wait() throws(RenderingError) {
        let lookup = SubmissionWaits.Lookup(ObjectIdentifier(self), as: StreamClaim.self)
        _ = SubmissionWaits.current?.ready(lookup, requiring: .exclusiveFrame) { () async throws(RenderingError) in
            try await self.released.value()
            return self
        }
        throw .unmet(.exclusiveFrame)
    }
}

struct PlanChanges: Sendable {
    private let revision: UInt64
    private var claim = StreamClaim()
    private var reserved: [ObjectIdentifier: StreamClaim] = [:]
    private var streams: [ObjectIdentifier: Pass.Plan.Stream.Snapshot] = [:]
    var finished: [@Sendable () -> Void] = []
    var prepared: [PreparedResources.Key: PreparedResources.Outputs] = [:]

    init(revision: UInt64) { self.revision = revision }

    func following() -> Self {
        var next = self
        next.reserved.merge(streams.mapValues { _ in claim }) { earlier, _ in earlier }
        next.claim = StreamClaim()
        next.finished = []
        return next
    }

    // --- [STREAMS]

    func snapshot(of stream: Pass.Plan.Stream) -> Pass.Plan.Stream.Snapshot { streams[ObjectIdentifier(stream)] ?? Pass.Plan.Stream.Snapshot(stream, at: revision) }

    func bound(_ stream: Pass.Plan.Stream) throws(RenderingError) -> Pass.Plan.Stream.Snapshot {
        let owner = stream.state.withLock(\.claim)
        let own = reserved[ObjectIdentifier(stream)] ?? claim
        try (owner === own ? nil : owner)?.wait()
        return snapshot(of: stream)
    }

    mutating func keep(_ snapshot: Pass.Plan.Stream.Snapshot) { streams[ObjectIdentifier(snapshot.stream)] = snapshot }

    func reserve(in history: FrameHistory) throws(RenderingError) {
        try RenderingError.require(revision == history.revision, .cancelled)
        try streams.forEach { id, snapshot throws(RenderingError) in
            let own = reserved[id] ?? claim
            let owner = try snapshot.stream.state.withLock { state throws(RenderingError) in
                let owner = state.claim ?? own
                try RenderingError.require(owner !== own || state.generation == snapshot.generation, .cancelled)
                state.claim = owner
                return owner
            }
            try (owner === own ? nil : owner)?.wait()
        }
    }

    // --- [OUTCOMES]

    func commit(in history: FrameHistory, isFinal: Bool) {
        streams.values.forEach { snapshot in snapshot.replaced.forEach { write in write.isHeld.store(false, ordering: .releasing) } }
        let (submitted, owners, made) = isFinal ? (streams, claims, prepared) : ([:], [], [:])
        submitted.values.forEach { snapshot in snapshot.stream.state.withLock { state in state.publish(snapshot) } }
        owners.forEach { owner in owner.released.resolve() }
        history.prepared.begin(made, from: claim)
    }

    func finish(in history: FrameHistory) {
        history.prepared.end(claim, isFinished: true)
        finished.forEach { run in run() }
    }

    func fail(in history: FrameHistory) {
        _ = claim.part.compareExchange(expected: .active, desired: .abandoned, ordering: .releasing)
        history.prepared.end(claim, isFinished: false)
        streams.values.forEach { snapshot in snapshot.created.forEach { write in write.isHeld.store(false, ordering: .releasing) } }
    }

    private var claims: [StreamClaim] { [claim] + reserved.values.uniqued(on: ObjectIdentifier.init) }

    func relinquish(_ part: StreamClaim.Part) {
        switch (part, claim.part.compareExchange(expected: .active, desired: part, ordering: .acquiringAndReleasing).original) {
        case (.abandoned, .retired), (.retired, .abandoned): discard(isAbandoned: true)
        default: ()
        }
    }

    func discard(isAbandoned: Bool = false) {
        streams.lazy.filter { id, _ in isAbandoned || reserved[id] == nil }.forEach { id, snapshot in
            let own = reserved[id] ?? claim
            snapshot.created.forEach { write in write.isHeld.store(false, ordering: .releasing) }
            snapshot.stream.state.withLock { state in state.claim = state.claim === own ? nil : state.claim }
        }
        (isAbandoned ? claims : [claim]).forEach { owner in owner.released.resolve() }
    }
}

final class PreparedResources: Sendable {
    struct Key: Hashable, Sendable {
        struct Output: Hashable, Sendable {
            let state: PlanResource.State
            let usage: MTLTextureUsage.RawValue
        }

        struct Input: Hashable, Sendable {
            let role: UInt32
            let version: UInt64
            let bytes: [UInt8]?
            let content: PlanContent
            let regions: [StorageIdentity.Region]
            let view: TextureKey?
            let minLOD: Float

            init?(_ resource: PlanResource, reading bound: Pass.Plan.Resource?) throws(RenderingError) {
                let parts = bound?.parts
                switch parts?.version {
                case let version? where parts?.accesses?.isEmpty != false:
                    (role, content, self.version, bytes) = (resource.role, resource.content, version, parts?.bytes)
                    regions = try bound?.allocation.map { allocation throws(RenderingError) in try StorageIdentity.regions(of: allocation, bytes: bound?.placement?.bytes) } ?? []
                    (view, minLOD) = (parts?.texture.map(TextureKey.init), parts?.texture?.minLOD ?? 0)
                case .some, nil: return nil
                }
            }
        }

        let bundles: [ShaderBundle]
        let pipelines: ObjectIdentifier?
        let shape: UInt64
        let outputs: [Output]
        let inputs: [Input]
    }

    struct Outputs: Sendable {
        private struct Source: Sendable { weak let allocation: (any MTLAllocation)? }

        private let sources: [Source]
        private weak let pipelines: PipelineLibrary?
        let resources: [UInt32: Pass.Plan.Resource]
        let bytes: Int

        func current(for key: Key) -> Self? { pipelines.map(ObjectIdentifier.init) == key.pipelines && sources.allSatisfy { source in source.allocation != nil } ? self : nil }

        init(_ resources: [UInt32: Pass.Plan.Resource], for key: Key, in plan: Pass.Plan, library: Pass.Library) {
            self.resources = resources
            pipelines = library.injected
            sources = key.inputs.compactMap { input in (plan.reading[input.role] ?? plan.writing[input.role])?.allocation.map { allocation in Source(allocation: allocation.storageRoot) } }
            let roots = resources.values.lazy.compactMap(\.allocation).flatMap(\.residentAllocations).uniqued(on: ObjectIdentifier.init)
            let stored = key.inputs.reduce(0) { total, input in total + (input.bytes?.count ?? 0) }
            bytes = roots.reduce(stored) { total, root in total + root.allocationBytes }
        }
    }

    private static let finished = Mutex<[ObjectIdentifier: BoundedCache<Key, Outputs>]>([:])
    private static let pressure = Task.detached(priority: .utility) {
        await MemoryPressure.levels(from: .warning).forEach { _ in extendLifetime(finished.withLock { finished in exchange(&finished, with: [:]) }) }
    }

    private let device: ObjectIdentifier
    private let limit: Int
    private let pending = Mutex<[(producer: StreamClaim, made: [Key: Outputs])]>([])

    init(device: any MTLDevice) { (self.device, limit) = (ObjectIdentifier(device), Int(clamping: device.recommendedMaxWorkingSetSize)) }

    func value(for key: Key) -> Outputs? {
        pending.withLock { [device] pending in
            pending.reversed().firstNonNil { batch in batch.made[key]?.current(for: key) } ?? Self.finished.withLock { finished in finished[device]?[key]?.current(for: key) }
        }
    }

    fileprivate func begin(_ made: [Key: Outputs], from producer: StreamClaim) {
        pending.withLock { pending in pending += made.isEmpty || producer.part.load(ordering: .acquiring) == .abandoned ? [] : [(producer, made)] }
    }

    fileprivate func end(_ producer: StreamClaim, isFinished: Bool) {
        let retired = pending.withLock { pending in
            pending.firstIndex { batch in batch.producer === producer }.map { index in
                let ended = pending.remove(at: index)
                let displaced = Self.finished.withLock { [device, limit] finished in
                    (isFinished ? ended.made : [:]).flatMap { key, outputs -> [(key: Key, value: Outputs)] in
                        _ = Self.pressure
                        return finished[device, default: BoundedCache(costLimit: limit) { _, outputs in (outputs.bytes, false) }].insert(outputs, forKey: key).displaced
                    }
                }
                return (ended, displaced)
            }
        }
        extendLifetime(retired)
    }

    func removePending() { extendLifetime(pending.withLock { pending in exchange(&pending, with: []) }) }
    func removeAll() { extendLifetime(Self.finished.withLock { [device] finished in finished.removeValue(forKey: device) }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderingError {
    package init(_ refusal: scheduling_refusal) {
        let (least, most, value) = unsafe (refusal.least, refusal.most, refusal.value)
        let control = unsafe refusal.control.map { name in unsafe String(cString: name) }
        let row = unsafe refusal.row == 0 ? nil : Int(refusal.row) - 1
        let place = [control, row.map { row in "[\(row)]" }].compactMap(\.self).joined()
        let reason =
            least <= most ? Refusal(value, outside: least...most, at: place, titled: control ?? place, row: row) : Refusal(.invalid, at: place, row: row, value: value, stating: "\(place) is \(value)")
        self = control == nil ? .unavailable(.plan) : .refused(reason)
    }
}

extension Dictionary where Key: RawRepresentable<UInt32>, Value == Pass.Plan.Resource? {
    public static func expected(_ roles: some Sequence<Key>) -> Self { Dictionary(roles.map { role in (role, Pass.Plan.Resource?.some(.expected)) }) { first, _ in first } }
}

extension Sequence<UInt32> {
    fileprivate var bits: UInt64 {
        get throws(RenderingError) {
            try folded(from: UInt64.zero) { bits, place throws(RenderingError) in
                try RenderingError.require(place < UInt64.bitWidth, .parameters)
                return bits | 1 << place
            }
        }
    }
}
