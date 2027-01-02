internal import Algorithms
internal import Concurrency
internal import Containers
internal import Darwin
internal import Encoding
internal import Foundation
internal import Host
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension Pass {
    @safe public struct Plan: Sendable {
        @MemberwiseInit(.public) public struct Role: RawRepresentable, Hashable, Sendable {
            public let rawValue: UInt32

            public init(_ role: some RawRepresentable<UInt32>) { rawValue = role.rawValue }

            public init(_ role: some RawRepresentable<UInt32>, offset: Int) throws(RenderingError) {
                let start = Int(role.rawValue)
                try RenderingError.require(offset >= 0 && offset < UInt64.bitWidth - start, .invalid, at: "role.offset", stating: "Role \(start) with offset \(offset) falls outside the role mask")
                rawValue = UInt32(start + offset)
            }

            public static func numbered<Key: RawRepresentable<UInt32> & Hashable, Value>(_ given: [Key: Value]) -> [Self: Value] {
                Dictionary(given.map { key, value in (Self(key), value) }) { first, _ in first }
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
                .array(values.span, version: version, accesses: accesses)
            }

            public static func array<Element: BitwiseCopyable>(_ values: Span<Element>, version: UInt64? = nil, accesses: [PassResourceUsage]? = nil) -> Self {
                values.withUnsafeBytes { bytes in unsafe .bytes(Array(bytes), version: version, accesses: accesses) }
            }
        }

        public struct Results: Sendable {
            let resources: [UInt32: Resource]

            public subscript(role: some RawRepresentable<UInt32>) -> Resource? { resources[role.rawValue] }

            @unsafe public func rows<Row: BitwiseCopyable>(of type: Row.Type, for role: some RawRepresentable<UInt32>, in rows: Range<Int>? = nil) throws(RenderingError) -> [Row] {
                let region = try rowRegion(of: type, for: role, in: rows)
                return try unsafe region.buffer.rows(of: type, offset: region.offset, count: region.count)
            }

            @unsafe public func withRows<Row: BitwiseCopyable, Value: ~Copyable>(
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

                func standing(at step: Int?, in revision: UInt64) -> Self {
                    let retained = self.revision == revision
                    let side = step.map { step in step == 0 ? nil : step & 1 } ?? (retained ? current : nil)
                    let held: [2 of Place?] = retained ? places : .init { index in places[index].map { place in Place(state: place.state, resource: place.resource) } }
                    return Self(places: held, current: side, revision: revision)
                }

                func place(for next: PlanResource, at side: Int, on device: any MTLDevice, reusing offered: Resource? = nil) throws(RenderingError) -> Place {
                    switch (places[side], offered) {
                    case (let known?, _) where known.state == next.state && known.isLocal(to: device): known
                    case (_, let offered?) where next.content.matches(offered, on: device): Place(state: next.state, resource: offered)
                    case (_, _): Place(state: next.state, resource: try next.content.made(on: device, usage: next.content.streamUsage))
                    }
                }
            }

            fileprivate struct State: Sendable {
                var pairs: [UInt32: Pair] = [:]
                var revision: UInt64 = 0
                var generation: UInt64 = 0
                var claim: StreamClaim?

                mutating func release(_ owner: StreamClaim, publishing snapshot: Snapshot?) -> [UInt32: Pair]? {
                    switch claim {
                    case let held? where held === owner: claim = nil
                    case .some, nil: return nil
                    }
                    switch snapshot {
                    case let snapshot? where generation == snapshot.generation:
                        generation &+= 1
                        revision = snapshot.revision
                        return exchange(&pairs, with: snapshot.pairs)
                    case .some, nil: return nil
                    }
                }
            }

            public struct Snapshot: Sendable {
                fileprivate let stream: Stream
                fileprivate let generation: UInt64
                fileprivate let revision: UInt64
                fileprivate private(set) var pairs: [UInt32: Pair]
                fileprivate private(set) var writes: [(created: Write, replaced: Write?)] = []

                fileprivate init(_ stream: Stream, at revision: UInt64? = nil, from observed: State? = nil) {
                    let state = observed ?? stream.state.withLock { $0 }
                    (self.stream, generation, self.revision, pairs) = (stream, state.generation, revision ?? state.revision, state.pairs)
                }

                func standing(at step: Int?) -> [UInt32: Pair] {
                    step == nil && pairs.values.allSatisfy { pair in pair.revision == revision } ? pairs : pairs.mapValues { pair in pair.standing(at: step, in: revision) }
                }

                public var allocations: [any MTLAllocation] {
                    pairs.sorted { first, second in first.key < second.key }.flatMap { _, pair in pair.places.indices.compactMap { side in pair.places[side]?.resource.allocation } }
                }

                public func states(of role: some RawRepresentable<UInt32>, at step: Int? = nil) -> (before: Resource?, current: Resource?) {
                    let side = step.map { step in 1 - (step & 1) }
                    let candidates = pairs.lazy.compactMap { number, pair -> (number: UInt32, now: Place, past: Place?)? in
                        switch pair.held(at: side) {
                        case (let index, let now)? where pair.revision == revision && now.state.role == role.rawValue: (number, now, pair.places[1 - index])
                        case .some, nil: nil
                        }
                    }
                    let found = candidates.min { first, second in first.number < second.number }
                    let continues = step != 0 && found?.past?.state == found?.now.state
                    return (continues ? found?.past?.held?.resource : nil, found?.now.held?.resource)
                }

                mutating func advance(_ resource: PlanResource, from earlier: Pair?, at step: Int?, on device: any MTLDevice) throws(RenderingError) -> Resource {
                    let pair = earlier ?? Pair().standing(at: step, in: revision)
                    let side = 1 - (pair.current ?? 0)
                    var (next, place) = (pair, try pair.place(for: resource, at: side, on: device))
                    let previous = pairs[resource.pair]?.places[side]
                    let write = Write()
                    writes.append((write, previous?.resource.allocation === place.resource.allocation ? previous?.write : nil))
                    place.write = write
                    (next.places[side], next.current, next.revision) = (place, side, revision)
                    pairs[resource.pair] = next
                    return place.resource
                }
            }

            fileprivate let state: Mutex<State>

            public init() { state = Mutex(State()) }
            package init(continuing snapshot: Snapshot) { state = Mutex(State(pairs: snapshot.standing(at: nil), revision: snapshot.revision)) }

            public var allocations: [any MTLAllocation] { submitted.allocations }
            public var submitted: Snapshot { Snapshot(self) }

            public func recorded(in graph: borrowing PassGraph) -> Snapshot { graph.plans.snapshot(of: self) }

            public func allocate(_ plan: Plan, on device: any MTLDevice, reusing allocations: [any MTLAllocation] = []) throws(RenderingError) {
                let earlier = submitted
                defer { extendLifetime(earlier) }
                let needed = try plan.keptResources.sorted { first, second in first.pair < second.pair }
                var occupied: [StorageIdentity.Region] = allocations.isEmpty ? [] : earlier.allocations.flatMap { allocation in StorageIdentity.regions(of: allocation) }
                let made = try needed.enumerated().map { index, next throws(RenderingError) -> (UInt32, Pair) in
                    var pair = earlier.pairs[next.pair] ?? Pair()
                    pair.places = try .init { side throws(RenderingError) in
                        let offered = allocations.dropFirst(index * pair.places.count + side).first
                        let regions = offered.map { allocation in StorageIdentity.regions(of: allocation) } ?? []
                        let reuse = StorageIdentity.overlaps(occupied, regions) ? nil : offered.flatMap(Resource.init)
                        let place = try pair.place(for: next, at: side, on: device, reusing: reuse)
                        occupied += place.resource.allocation === offered ? regions : []
                        return place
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
                    try RenderingError.require(state.generation == earlier.generation, .cancelled)
                    try RenderingError.require(isKept || state.claim == nil, .exclusiveFrame)
                    (state.pairs, state.generation) = isKept ? (state.pairs, state.generation) : (pairs, state.generation &+ 1)
                }
            }

            public func removeAll() {
                let retired = state.withLock { state in
                    let retired = state.pairs
                    (state.pairs, state.generation) = ([:], state.generation &+ 1)
                    return retired
                }
                extendLifetime(retired)
            }
        }

        let stream: Stream?
        let step: Int?
        private let request: Result<scheduling_request, RenderingError>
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
            func numbered(_ bindings: [Role: Resource]) -> [UInt32: Resource] { Dictionary(bindings.map { key, value in (key.rawValue, value) }) { first, _ in first } }
            func extent(of bindings: [UInt32: Resource]) -> SIMD2<Int>? { bindings.lazy.filter { $0.value.texture != nil }.min { earlier, later in earlier.key < later.key }?.value.texture?.extent }
            let supplied = reading.compactMapValues(\.self)
            let read = numbered(supplied)
            let written = numbered(writing)
            let outputs = Set(making.map(\.rawValue))
            let dimensions: SIMD2<Int> = size ?? extent(of: written) ?? extent(of: read) ?? .zero
            request = Result { () throws(RenderingError) in
                try RenderingError.require(
                    read.count == supplied.count && written.count == writing.count && outputs.count == making.count, .repeated, at: "role", stating: "Two bindings have the same role number")
                let width = try UInt32(whole: dimensions.x, at: "width")
                let height = try UInt32(whole: dimensions.y, at: "height")
                let held = try read.keys.bits(at: "held")
                let wanted = try outputs.union(written.keys).bits(at: "wanted")
                return scheduling_request(width: width, height: height, kept: 0, held: held, wanted: wanted)
            }
            (self.reading, self.writing, self.making) = (read, written, outputs)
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
                return try unsafe storage.read(requested(keeping: .max), by: ask) { stated, _ in unsafe Past(pictures: stated.earlier == 0 ? nil : Int(stated.earlier), carried: stated.carried) }
            }
        }

        public var kept: [UInt64] { get throws(RenderingError) { try keptResources.map(\.identity) } }

        public var reach: PictureWindows.Reach {
            get throws(RenderingError) {
                var storage = PlanStorage()
                return try unsafe asked(using: &storage) { stated, _, _ in
                    let around = unsafe SIMD2(Int(stated.reach.0), Int(stated.reach.1))
                    return PictureWindows.Reach(margin: around.min() == 0 ? nil : around &- 1, step: unsafe Int(stated.step))
                }
            }
        }

        fileprivate var keptResources: [PlanResource] {
            get throws(RenderingError) {
                var storage = PlanStorage()
                return try unsafe asked(using: &storage) { _, resources, _ in resources.filter { resource in resource.source == .next } }
            }
        }

        private func requested(keeping pairs: UInt64) throws(RenderingError) -> scheduling_request {
            var query = try request.get()
            query.kept = pairs
            return query
        }

        @unsafe func asked<Value>(
            using storage: inout PlanStorage, following pairs: [UInt32: Stream.Pair] = [:], keeping mask: UInt64 = .max, on device: (any MTLDevice)? = nil,
            _ body: (scheduling_plan, [PlanResource], UnsafeRawBufferPointer) throws(RenderingError) -> Value
        ) throws(RenderingError) -> Value {
            let held = try pairs.lazy.filter { _, pair in pair.held() != nil }.map(\.key).bits(at: "kept") & mask
            let (answer, lost) = try unsafe storage.read(requested(keeping: held), by: ask) { stated, bytes throws(RenderingError) -> (Value?, UInt64) in
                let resources = try unsafe PlanResource.resources(of: stated, in: bytes, writing: writing)
                let lost = try resources.lazy.filter { resource in resource.source == .previous && device.flatMap { device in pairs[resource.pair]?.content(serving: resource, on: device) } == nil }
                    .map(\.pair).bits(at: "kept")
                try RenderingError.require(lost & ~held == 0, .requiredInput)
                return (try lost == 0 ? unsafe body(stated, resources, bytes) : nil, lost)
            }
            return try answer.value { () throws(RenderingError) in try unsafe asked(using: &storage, following: pairs, keeping: held & ~lost, on: device, body) }
        }

        public func run(label: String, on ring: FrameRing) async throws(RenderingError) -> Results {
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
    static let headerSize = unsafe MemoryLayout<scheduling_plan>.size
    private var storage = Data()

    @unsafe mutating func read<Value>(
        _ request: scheduling_request, by ask: (UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
        _ body: (scheduling_plan, UnsafeRawBufferPointer) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        func answer(in room: UnsafeMutableRawBufferPointer) throws(RenderingError) -> (value: Value?, needed: Int) {
            unsafe room.baseAddress?.storeBytes(of: scheduling_plan(), as: scheduling_plan.self)
            let needed = try withUnsafePointer(to: request) { request throws(RenderingError) in
                try unsafe RenderingError.written { refusal in unsafe ask(request, room.baseAddress, room.count, refusal) }
            }
            try RenderingError.require(
                needed >= Self.headerSize && needed <= Int(MACH_VM_MAX_ADDRESS_RAW), .malformed, at: "plan.size", stating: "The planner returned an invalid size of \(needed) bytes")
            switch needed {
            case ...room.count:
                let bytes = unsafe UnsafeRawBufferPointer(start: room.baseAddress, count: needed)
                return try unsafe (.some(body(bytes.load(as: scheduling_plan.self), bytes)), needed)
            default: return (nil, needed)
            }
        }
        let (value, needed) = try unsafe storage.isEmpty ? answer(in: .init(start: nil, count: 0)) : storage.withUnsafeMutableBytes(answer)
        return try value.value { () throws(RenderingError) in
            let alignment = MemoryLayout<SIMD16<UInt8>>.alignment
            let size = RecordArena.aligned(needed, alignment: alignment)
            let memory = try unsafe RenderingError.require(aligned_alloc(alignment, size), or: .unavailable(.plan))
            storage = unsafe Data(bytesNoCopy: memory, count: needed, deallocator: .free)
            let written = try unsafe storage.withUnsafeMutableBytes(answer)
            return try RenderingError.require(
                written.value, or: .refused(.init(.malformed, at: "plan.size", stating: "The plan grew from \(needed) to \(written.needed) bytes during a single request")))
        }
    }
}

final class StreamClaim: Sendable {
    enum Part { case abandoned, retired }

    private enum Phase: Equatable {
        case recording, submitted, succeeded
        case waiting(Part)
        case released
    }

    fileprivate let released = Deferred<Void, RenderingError>()
    private let phase = Mutex(Phase.recording)

    fileprivate var isPending: Bool { phase.withLock { $0 == .submitted } }

    private func advance(from expected: Phase, to next: Phase) -> Bool {
        phase.withLock { phase in
            let accepted = phase == expected
            phase = accepted ? next : phase
            return accepted
        }
    }

    fileprivate func submit() -> Bool { advance(from: .recording, to: .submitted) }
    fileprivate func succeed() -> Bool { advance(from: .submitted, to: .succeeded) }
    fileprivate func discard() { phase.withLock { $0 = .released } }

    fileprivate func relinquish(_ part: Part) -> Bool {
        phase.withLock { phase in
            let (next, complete): (Phase, Bool) =
                switch phase {
                case .waiting(let other) where other != part: (.released, true)
                case .waiting, .released: (phase, false)
                case .recording, .submitted, .succeeded: (.waiting(part), false)
                }
            phase = next
            return complete
        }
    }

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
    private var streams: [ObjectIdentifier: (owner: StreamClaim, snapshot: Pass.Plan.Stream.Snapshot)] = [:]
    var finished: [@Sendable () -> Void] = []
    var prepared: [PreparedResources.Key: PreparedResources.Outputs] = [:]

    init(revision: UInt64) { self.revision = revision }

    func following() -> Self {
        var next = self
        next.claim = StreamClaim()
        next.finished = []
        return next
    }

    // --- [STREAMS]

    func snapshot(of stream: Pass.Plan.Stream) -> Pass.Plan.Stream.Snapshot { streams[ObjectIdentifier(stream)]?.snapshot ?? Pass.Plan.Stream.Snapshot(stream, at: revision) }

    func bound(_ stream: Pass.Plan.Stream) throws(RenderingError) -> Pass.Plan.Stream.Snapshot {
        let held = streams[ObjectIdentifier(stream)]
        let state = stream.state.withLock { $0 }
        try (state.claim === (held?.owner ?? claim) ? nil : state.claim)?.wait()
        return held?.snapshot ?? Pass.Plan.Stream.Snapshot(stream, at: revision, from: state)
    }

    mutating func keep(_ snapshot: Pass.Plan.Stream.Snapshot) {
        let id = ObjectIdentifier(snapshot.stream)
        streams[id] = (streams[id]?.owner ?? claim, snapshot)
    }

    func reserve(in history: FrameHistory) throws(RenderingError) {
        try RenderingError.require(revision == history.revision, .cancelled)
        try streams.values.forEach { own, snapshot throws(RenderingError) in
            let other = try snapshot.stream.state.withLock { state throws(RenderingError) -> StreamClaim? in
                switch state.claim {
                case let owner? where owner !== own: return owner
                case .some, nil:
                    try RenderingError.require(state.generation == snapshot.generation, .cancelled)
                    state.claim = own
                    return nil
                }
            }
            try other?.wait()
        }
    }

    // --- [OUTCOMES]

    func commit(in history: FrameHistory, isFinal: Bool) {
        streams.values.forEach { _, snapshot in snapshot.writes.forEach { write in write.replaced?.isHeld.store(false, ordering: .releasing) } }
        let publication = claim.submit() && isFinal && revision == history.revision ? history.prepared : nil
        publication?.begin(prepared, from: claim)
        release((isFinal ? streams : [:]).values, publishing: publication != nil)
    }

    func finish(in history: FrameHistory) {
        let succeeded = history.prepared.end(claim, completing: true, current: revision == history.revision)
        (succeeded ? finished : []).forEach { run in run() }
    }

    func fail(in history: FrameHistory) {
        relinquish(.abandoned)
        history.prepared.end(claim, completing: false)
        streams.values.forEach { _, snapshot in snapshot.writes.forEach { write in write.created.isHeld.store(false, ordering: .releasing) } }
    }

    func relinquish(_ part: StreamClaim.Part) { release((claim.relinquish(part) ? streams : [:]).values) }

    func discard() {
        claim.discard()
        release(streams.values.lazy.filter { owner, _ in owner === claim })
    }

    private func release<Claims: Collection>(_ released: Claims, publishing: Bool = false) where Claims.Element == (owner: StreamClaim, snapshot: Pass.Plan.Stream.Snapshot) {
        released.forEach { owner, snapshot in
            let retired = snapshot.stream.state.withLock { state in state.release(owner, publishing: publishing ? snapshot : nil) }
            (retired == nil ? snapshot.writes : []).forEach { write in write.created.isHeld.store(false, ordering: .releasing) }
            extendLifetime(retired)
        }
        released.lazy.map(\.owner).uniqued(on: ObjectIdentifier.init).forEach { owner in owner.released.resolve() }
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
            let inputs = key.inputs.lazy.compactMap { input in (plan.reading[input.role] ?? plan.writing[input.role])?.allocation?.storageRoot }
            sources = inputs.uniqued(on: ObjectIdentifier.init).map { Source(allocation: $0) }
            let roots = resources.values.lazy.compactMap(\.allocation).flatMap(\.residentAllocations).uniqued(on: ObjectIdentifier.init)
            let stored = key.inputs.lazy.uniqued(on: \.role).reduce(Int128.zero) { total, input in total + Int128(input.bytes?.count ?? 0) }
            bytes = Int(clamping: roots.reduce(stored) { total, root in total + Int128(root.allocationBytes) })
        }
    }

    static func cache(limit: Int) -> BoundedCache<Key, Outputs> { BoundedCache(costLimit: limit) { _, output in (output.bytes, false) } }

    private static let finished = Mutex<[ObjectIdentifier: BoundedCache<Key, Outputs>]>([:])
    private static let pressure = Task.detached(priority: .utility) {
        await MemoryPressure.levels(from: .warning).forEach { _ in extendLifetime(finished.withLock { finished in exchange(&finished, with: [:]) }) }
    }

    private let device: ObjectIdentifier
    private let limit: Int
    private let pending = Mutex<[(producer: StreamClaim, made: [Key: Outputs])]>([])

    init(device: any MTLDevice) { (self.device, limit) = (ObjectIdentifier(device), Int(clamping: device.recommendedMaxWorkingSetSize)) }

    func value(for key: Key) -> Outputs? {
        let held = pending.withLock { pending in pending.reversed().firstNonNil { batch in batch.producer.isPending ? batch.made[key] : nil } }
        return held?.current(for: key) ?? Self.finished.withLock { [device] finished in finished[device]?[key] }?.current(for: key)
    }

    fileprivate func begin(_ made: [Key: Outputs], from producer: StreamClaim) { pending.withLock { pending in pending += !made.isEmpty && producer.isPending ? [(producer, made)] : [] } }

    @discardableResult fileprivate func end(_ producer: StreamClaim, completing: Bool, current: Bool = true) -> Bool {
        let (success, retired) = pending.withLock { pending in
            let success = completing && producer.succeed()
            let retired = pending.firstIndex { batch in batch.producer === producer }.map { index in
                let made = pending[index].made
                func publish(into cache: inout BoundedCache<Key, Outputs>) -> [(key: Key, value: Outputs)] { made.flatMap { key, output in cache.insert(output, forKey: key).displaced } }
                let displaced =
                    success && current && !made.isEmpty
                    ? Self.finished.withLock { [device, limit] finished in
                        _ = Self.pressure
                        return publish(into: &finished[device, default: Self.cache(limit: limit)])
                    } : []
                return (pending.remove(at: index), displaced)
            }
            return (success, retired)
        }
        extendLifetime(retired)
        return success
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
    fileprivate func bits(at place: String) throws(RenderingError) -> UInt64 {
        try folded(from: UInt64.zero) { bits, number throws(RenderingError) in
            try RenderingError.require(number < UInt64.bitWidth, .invalid, at: place, stating: "Bit \(number) falls outside the \(UInt64.bitWidth)-bit mask")
            return bits | 1 << number
        }
    }
}
