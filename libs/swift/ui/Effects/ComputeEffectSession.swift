internal import Algorithms
internal import ConcurrencyExtras
internal import Containers
internal import Encoding
public import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let revisions = Atomic<UInt64>(0)

// --- [TYPES] ---------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    public final class Allocator: Sendable {
        public let device: any MTLDevice
        private let earlier: SolverMemory?
        private let held = Mutex(SolverMemory())

        init(on device: any MTLDevice, continuing earlier: SolverMemory? = nil) { (self.device, self.earlier) = (device, earlier) }

        var memory: SolverMemory { held.withLock(\.self) }

        public func track(_ allocation: any MTLAllocation) { track([allocation]) }
        public func track(_ allocations: some Collection<any MTLAllocation> & Sendable) { held.withLock { held in held.resources.append(contentsOf: allocations) } }

        public func texture(
            width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
        ) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
            descriptor.textureType = depth != nil ? .type3D : slices != nil ? .type2DArray : .type2D
            (descriptor.depth, descriptor.arrayLength, descriptor.mipmapLevelCount) = (depth ?? 1, slices ?? 1, levels)
            (descriptor.usage, descriptor.storageMode) = (usage, .private)
            let built = try device.texture(descriptor, label: label)
            track(built)
            return built
        }

        public func pyramid(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int = .max) throws(RenderingError) -> MipPyramid {
            let built = try MipPyramid(width: width, height: height, pixelFormat: pixelFormat, levels: count, on: device)
            track(built.texture)
            return built
        }

        public func buffer<Element: BitwiseCopyable>(of type: Element.Type, count: Int, options: MTLResourceOptions = .storageModePrivate, label: String? = nil) throws(RenderingError) -> any MTLBuffer
        { try tracked(device.buffer(of: type, count: count, options: options, label: label)) }

        public func buffer(copying value: borrowing some BitwiseCopyable, label: String? = nil) throws(RenderingError) -> any MTLBuffer { try tracked(device.buffer(copying: value, label: label)) }

        public func buffer<Element: BitwiseCopyable>(copying values: Span<Element>, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
            try tracked(device.buffer(copying: values, label: label))
        }

        public func stream(opening plan: (Pass.Plan.Stream) throws(RenderingError) -> Pass.Plan) throws(RenderingError) -> Pass.Plan.Stream {
            let place = held.withLock(\.streams.count)
            let prior = earlier.flatMap { earlier in earlier.streams.dropFirst(place).first }
            let stream = prior.map { prior in Pass.Plan.Stream(continuing: prior.submitted) } ?? Pass.Plan.Stream()
            try stream.allocate(plan(stream), on: device)
            held.withLock { held in held.streams.append(stream) }
            return stream
        }

        private func tracked(_ buffer: any MTLBuffer) -> any MTLBuffer {
            track(buffer)
            return buffer
        }
    }

    public struct Identity: Hashable, Sendable {
        static let root = Self(parts: [])

        private var parts: [ConcurrencyExtras.AnyHashableSendable]

        private init(parts: [ConcurrencyExtras.AnyHashableSendable]) { self.parts = parts }

        public init<each Key: Hashable & Sendable>(_ key: repeat each Key) {
            parts = [ConcurrencyExtras.AnyHashableSendable(ObjectIdentifier((repeat each Key).self))]
            repeat parts.append(ConcurrencyExtras.AnyHashableSendable(each key))
        }

        var isEmpty: Bool { parts.isEmpty }

        func appending(_ part: some Hashable & Sendable) -> Self {
            let added = (part as? Self)?.parts ?? [ConcurrencyExtras.AnyHashableSendable(ObjectIdentifier(type(of: part))), ConcurrencyExtras.AnyHashableSendable(part)]
            return Self(parts: parts + added)
        }

        func lies(in scope: Self) -> Bool { parts.starts(with: scope.parts) }
    }

    struct RecordKey<Record: NativeRecord & Sendable>: Hashable, Sendable {
        let record: Record

        init(_ record: Record) { self.record = record }

        func hash(into hasher: inout Hasher) { record.hash(into: &hasher) }
    }

    struct Slot: Hashable {
        let scope: Identity
        let owner: ObjectIdentifier
    }

    final class Storage: Sendable {
        fileprivate let ring: FrameRing?
        fileprivate let held: Mutex<State>
        let solvers = SolverSchedule()

        fileprivate init(ring: FrameRing?) {
            self.ring = ring
            held = Mutex(State(queue: ring?.commandQueue))
        }

        deinit { change { state in state.isResident = false } }

        @discardableResult fileprivate func change<Answer: Sendable, Failure: Error>(_ edit: (inout State) throws(Failure) -> Answer) throws(Failure) -> Answer {
            let (answer, earlier) = try held.withLock { state throws(Failure) in
                let earlier = state
                let answer = try edit(&state)
                let (before, after, owner) = (earlier.residents, state.residents, ObjectIdentifier(self))
                ring?.residency.updatePersistent(adding: after.filter { id, _ in before[id] == nil }.values, removing: before.filter { id, _ in after[id] == nil }.values, owner: owner)
                ring?.residency.setRequested(!after.isEmpty, owner: owner)
                return (answer, earlier)
            }
            extendLifetime(earlier)
            return answer
        }

        fileprivate func evict(_ scope: Identity) {
            change { state in state.evict(scope) }
            solvers.evict(scope)
        }
    }

    fileprivate final class Claim: Sendable {}

    fileprivate struct Entry: Sendable {
        let key: Identity
        let value: any Sendable
        let memory: [any MTLAllocation]
    }

    fileprivate struct State: Sendable {
        var queue: (any MTL4CommandQueue)?
        var revision: UInt64 = 0
        var isResident = false
        var needsFrame = false
        var history = 0
        var resources: [Slot: Entry] = [:]
        var claims: [Slot: Claim] = [:]

        var residents: [ObjectIdentifier: any MTLAllocation] { isResident ? QueueResidency.roots(of: resources.values.flatMap(\.memory)).keyed(by: ObjectIdentifier.init) : [:] }

        func entry(in slot: Slot, for key: Identity, on queue: any MTL4CommandQueue, at revision: UInt64) throws(RenderingError) -> Entry? {
            try RenderingError.require((self.queue ?? queue) === queue, .sameRing)
            try RenderingError.require(revision >= self.revision, .cancelled)
            return revision == self.revision ? resources[slot].flatMap { entry in entry.key == key ? entry : nil } : nil
        }

        mutating func evict(_ scope: Identity) {
            resources = resources.filter { slot, _ in !slot.scope.lies(in: scope) }
            claims = claims.filter { slot, _ in !slot.scope.lies(in: scope) }
        }
    }

    private struct LoopSide: Hashable, Sendable { let isOdd: Bool }

    public let device: any MTLDevice
    let storage: Storage
    let stage: StageTime
    private let path: Identity

    public convenience init(device: any MTLDevice) { self.init(device: device, storage: Storage(ring: nil)) }
    public convenience init(ring: FrameRing) { self.init(device: ring.device, storage: Storage(ring: ring)) }

    private init(device: any MTLDevice, storage: Storage, path: Identity = .root, stage: StageTime = StageTime()) {
        (self.device, self.storage, self.path, self.stage) = (device, storage, path, stage)
    }

    public var shared: ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, path: stage.root, stage: stage) }

    public var isResident: Bool {
        get { storage.held.withLock(\.isResident) }
        set { storage.change { state in state.isResident = newValue } }
    }

    public var history: Int {
        get { storage.held.withLock(\.history) }
        set { storage.held.withLock { state in state.history = max(0, newValue) } }
    }

    var scope: Identity { stage.turn.map { turn in path.appending(LoopSide(isOdd: !turn.isMultiple(of: 2))) } ?? path }

    // --- [SCOPING]

    public func instance(_ id: some Hashable & Sendable) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, path: path.appending(id), stage: stage) }

    func rooted(at id: some Hashable & Sendable) -> ComputeEffectSession {
        let own = path.appending(id)
        return ComputeEffectSession(device: device, storage: storage, path: own, stage: stage.with { stage in stage.root = own })
    }

    func staged(_ change: (inout StageTime) -> Void) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, path: path, stage: stage.with(change)) }

    func paced(_ pace: @escaping @Sendable (Double) -> Double) -> ComputeEffectSession {
        staged { [stage, path] next in
            next.place = path
            next.paced = { time in pace(stage.shown(at: time)) }
        }
    }

    // --- [LIFECYCLE]

    public func requestFrame(while isWaiting: Bool = true) { storage.held.withLock { state in state.needsFrame = state.needsFrame || isWaiting } }
    func takeFrameRequest() -> Bool { storage.held.withLock { state in exchange(&state.needsFrame, with: false) } }

    public func reset() {
        storage.evict(scope)
        storage.change { state in state = scope.isEmpty ? State(queue: storage.ring?.commandQueue, isResident: state.isResident, history: state.history) : state }
    }

    // --- [RESOURCES]

    public func resources<Value: Sendable>(of owner: Any.Type, for key: Identity, in graph: borrowing PassGraph, make: (Allocator) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        let (slot, claim) = (Slot(scope: scope, owner: ObjectIdentifier(owner)), Claim())
        let (queue, revision) = (graph.commandQueue, graph.historyRevision)
        try RenderingError.require(queue.device === device, .sameRing)
        let found = try storage.held.withLock { state throws(RenderingError) in try state.entry(in: slot, for: key, on: queue, at: revision) }
        func reserved() throws(RenderingError) -> Entry? {
            storage.solvers.bind(to: revision)
            return try storage.change { state throws(RenderingError) in
                let entry = try state.entry(in: slot, for: key, on: queue, at: revision)
                let fresh = State(queue: queue, revision: revision, isResident: state.isResident, needsFrame: state.needsFrame, history: state.history)
                state = state.revision == revision ? state : fresh
                (state.queue, state.claims[slot]) = (queue, entry == nil ? claim : state.claims[slot])
                return entry
            }
        }
        func made() throws(RenderingError) -> Entry {
            let allocator = Allocator(on: device)
            switch Result(catching: { () throws(RenderingError) in try make(allocator) }) {
            case .failure(let error):
                storage.change { state in state.claims = state.claims.filter { _, held in held !== claim } }
                throw error
            case .success(let value):
                let own = Entry(key: key, value: value, memory: allocator.memory.allocations)
                return storage.change { state in
                    let isCurrent = state.claims[slot] === claim && state.revision == revision && state.queue === queue
                    let winner = state.resources[slot].flatMap { entry in entry.key == key && entry.value is Value ? entry : nil }
                    (state.resources[slot], state.claims[slot]) = isCurrent ? (own, nil) : (state.resources[slot], state.claims[slot])
                    return isCurrent ? own : winner ?? own
                }
            }
        }
        func opened() throws(RenderingError) -> Entry {
            switch try reserved() {
            case let kept?: kept
            case nil: try made()
            }
        }
        let entry =
            switch found {
            case let found?: found
            case nil: try opened()
            }
        graph.retainAllocations(entry.memory)
        return try RenderingError.require(entry.value as? Value, or: .unmet(.parameters))
    }

    public func pyramid(of owner: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, in graph: borrowing PassGraph) throws(RenderingError) -> MipPyramid {
        try resources(of: owner, for: .init(width, height, pixelFormat, min(max(levels, 1), MipPyramid.levelCount(width: width, height: height))), in: graph) { allocator throws(RenderingError) in
            try allocator.pyramid(width: width, height: height, pixelFormat: pixelFormat, levels: levels)
        }
    }

    func prepared<Held: Sendable>(
        of owner: Any.Type, for key: Identity, into graph: inout PassGraph, make: (Allocator) throws(RenderingError) -> Held, filling passes: (Held, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) -> Prepared<Held> {
        let made = try resources(of: owner, for: key, in: graph) { allocator throws(RenderingError) in Prepared(try make(allocator)) }
        try made.unfilled?.fill(in: &graph) { graph throws(RenderingError) in try EffectLibrary.encode(passes(made.held, &graph), into: &graph) }
        return made
    }

    func held(by owner: Any.Type, in graph: borrowing PassGraph) -> (any Sendable)? {
        let revision = graph.historyRevision
        return storage.held.withLock { state in state.revision == revision ? state.resources[Slot(scope: scope, owner: ObjectIdentifier(owner))]?.value : nil }
    }
}

final class Prepared<Held: Sendable>: Sendable {
    let held: Held
    let revision = revisions.wrappingAdd(1, ordering: .relaxed).newValue
    private let isFilled = Atomic(false)

    init(_ held: Held) { self.held = held }

    fileprivate var unfilled: Prepared? { isFilled.load(ordering: .acquiring) ? nil : self }

    fileprivate func fill(in graph: inout PassGraph, _ encode: (inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
        try graph.prepare(self, onSubmission: { [self] in isFilled.store(true, ordering: .releasing) }, encode)
    }
}
