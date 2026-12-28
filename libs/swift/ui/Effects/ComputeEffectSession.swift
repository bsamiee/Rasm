internal import Algorithms
internal import ConcurrencyExtras
public import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    public final class Allocator: Sendable {
        public let device: any MTLDevice
        private let earlier: [any MTLAllocation]
        private let held = Mutex<[any MTLAllocation]>([])

        internal init(on device: any MTLDevice, continuing earlier: [any MTLAllocation] = []) { (self.device, self.earlier) = (device, earlier) }

        internal var memory: [any MTLAllocation] { held.withLock(\.self) }

        public func track(_ allocation: any MTLAllocation) { track([allocation]) }

        public func track(_ allocations: some Sequence<any MTLAllocation>) {
            let allocations = Array(allocations)
            held.withLock { held in held += allocations }
        }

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

        private func tracked(_ buffer: any MTLBuffer) -> any MTLBuffer {
            track(buffer)
            return buffer
        }

        public func stream(opening plan: (Pass.Plan.Stream) throws(RenderingError) -> Pass.Plan) throws(RenderingError) -> Pass.Plan.Stream {
            let stream = Pass.Plan.Stream()
            try stream.allocate(plan(stream), on: device, reusing: earlier)
            track(stream.allocations)
            return stream
        }
    }

    internal struct Identity: Hashable, Sendable {
        static let root = Self(parts: [])

        private var parts: [ConcurrencyExtras.AnyHashableSendable]

        private init(parts: [ConcurrencyExtras.AnyHashableSendable]) { self.parts = parts }

        init<each Key: Hashable & Sendable>(_ key: repeat each Key) {
            parts = [ConcurrencyExtras.AnyHashableSendable(ObjectIdentifier((repeat each Key).self))]
            repeat parts.append(ConcurrencyExtras.AnyHashableSendable(each key))
        }

        var isEmpty: Bool { parts.isEmpty }

        func appending(_ part: some Hashable & Sendable) -> Self {
            var identity = self
            identity.parts.append(ConcurrencyExtras.AnyHashableSendable(part))
            return identity
        }

        func lies(in scope: Self) -> Bool { parts.starts(with: scope.parts) }
    }

    internal struct Slot: Hashable {
        let scope: Identity
        let owner: ObjectIdentifier
    }

    private struct LoopSide: Hashable, Sendable { let isOdd: Bool }

    internal struct Entry {
        let key: Identity
        let value: any Sendable
        let memory: [any MTLAllocation]
    }

    internal struct State {
        fileprivate var queue: (any MTL4CommandQueue)?
        fileprivate var isResident = false
        fileprivate var needsFrame = false
        fileprivate(set) var revision: UInt64 = 0
        fileprivate(set) var history = 0
        fileprivate(set) var resources: [Slot: Entry] = [:]
        var evolved: [(scope: Identity, run: SolverRun)] = []
        var seats: [SolverSeat: (lane: Int, moment: Double)] = [:]
        var solvers: [Slot: Identity] = [:]
        var reader: SolverReader?
        var sought: Double?

        fileprivate var residentRoots: [ObjectIdentifier: any MTLAllocation] { isResident ? ResidencyLedger.roots(of: resources.values.lazy.flatMap(\.memory)).keyed(by: ObjectIdentifier.init) : [:] }

        fileprivate mutating func evict(_ scope: Identity) {
            resources = resources.filter { slot, _ in !slot.scope.lies(in: scope) }
            evolved = evolved.filter { entry in !entry.scope.lies(in: scope) }
            seats = seats.filter { seat, _ in !seat.slot.scope.lies(in: scope) }
            solvers = solvers.filter { slot, _ in !slot.scope.lies(in: scope) }
        }
    }

    internal final class Storage: Sendable {
        fileprivate let ring: FrameRing?
        let held: Mutex<State>

        fileprivate init(ring: FrameRing?) {
            self.ring = ring
            var state = State()
            state.queue = ring?.commandQueue
            held = Mutex(state)
        }

        deinit { change { state in state.isResident = false } }

        fileprivate func change(_ edit: (inout State) -> Void) {
            held.withLock { state in
                let before = state.residentRoots
                edit(&state)
                let (after, owner) = (state.residentRoots, ObjectIdentifier(self))
                ring?.residency.updatePersistent(adding: after.lazy.filter { before[$0.key] == nil }.map(\.value), removing: before.lazy.filter { after[$0.key] == nil }.map(\.value), owner: owner)
                ring?.residency.setRequested(!after.isEmpty, owner: owner)
            }
        }
    }

    public let device: any MTLDevice
    internal let storage: Storage
    internal let stage: StageTime
    private let path: Identity

    internal var scope: Identity { stage.turn.map { turn in path.appending(LoopSide(isOdd: !turn.isMultiple(of: 2))) } ?? path }

    public convenience init(device: any MTLDevice) { self.init(device: device, storage: Storage(ring: nil)) }

    public convenience init(ring: FrameRing) { self.init(device: ring.device, storage: Storage(ring: ring)) }

    private init(device: any MTLDevice, storage: Storage, path: Identity = .root, stage: StageTime = StageTime()) {
        (self.device, self.storage, self.path, self.stage) = (device, storage, path, stage)
    }

    public func instance(_ id: some Hashable & Sendable) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, path: path.appending(id), stage: stage) }

    public var shared: ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, stage: stage) }

    internal func staged(_ change: (inout StageTime) -> Void) -> ComputeEffectSession {
        var stage = stage
        change(&stage)
        return ComputeEffectSession(device: device, storage: storage, path: path, stage: stage)
    }

    internal func paced(_ pace: @escaping @Sendable (Double) -> Double) -> ComputeEffectSession {
        staged { [stage, path] next in
            next.place = path
            next.paced = { time in pace(stage.shown(at: time)) }
        }
    }

    public var isResident: Bool {
        get { storage.held.withLock(\.isResident) }
        set { storage.change { state in state.isResident = newValue } }
    }

    public func requestFrame() { storage.held.withLock { state in state.needsFrame = true } }

    internal func takeFrameRequest() -> Bool { storage.held.withLock { state in exchange(&state.needsFrame, with: false) } }

    public var history: Int {
        get { storage.held.withLock(\.history) }
        set { storage.held.withLock { state in state.history = max(0, newValue) } }
    }

    public func reset() {
        storage.change { state in
            state.evict(scope)
            (state.queue, state.revision) = scope.isEmpty ? (storage.ring?.commandQueue, 0) : (state.queue, state.revision)
        }
    }

    // --- [RESOURCES]

    public func resources<each Key: Hashable & Sendable, Value: Sendable>(
        of owner: Any.Type, for key: (repeat each Key), in graph: borrowing PassGraph, make: (Allocator) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let (slot, key) = (Slot(scope: scope, owner: ObjectIdentifier(owner)), Identity(repeat each key))
        let (queue, revision) = (graph.commandQueue, graph.historyRevision)
        let (entry, isStale) = try storage.held.withLock { state throws(RenderingError) -> (Entry?, Bool) in
            try RenderingError.require((state.queue ?? queue) === queue && queue.device === device, .sameRing)
            state.queue = queue
            return (state.resources[slot].flatMap { entry in entry.key == key && state.revision == revision ? entry : nil }, state.revision != revision)
        }
        switch entry.flatMap({ entry in entry.value as? Value }) {
        case let value?:
            graph.retainAllocations(SubmissionRetentions(allocations: entry?.memory ?? []))
            return value
        case nil:
            storage.change { state in
                (state.resources, state.evolved, state.seats) = isStale ? ([:], [], [:]) : (state.resources, state.evolved, state.seats)
                state.revision = revision
            }
            let allocator = Allocator(on: device)
            let value = try make(allocator)
            let made = Entry(key: key, value: value, memory: allocator.memory)
            storage.change { state in state.resources[slot] = made }
            graph.retainAllocations(SubmissionRetentions(allocations: made.memory))
            return value
        }
    }

    internal func prepared<each Key: Hashable & Sendable, Held: Sendable>(
        of owner: Any.Type, for key: (repeat each Key), into graph: inout PassGraph, make: (Allocator) throws(RenderingError) -> Held,
        filling passes: (Held, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) -> Held {
        let made = try resources(of: owner, for: (repeat each key), in: graph) { allocator throws(RenderingError) in Prepared(try make(allocator)) }
        switch made.isFilled.load(ordering: .acquiring) {
        case true: ()
        case false:
            try graph.prepare(made, onSubmission: { made.isFilled.store(true, ordering: .releasing) }) { graph throws(RenderingError) in
                try EffectLibrary.encode(passes(made.held, &graph), into: &graph)
            }
        }
        return made.held
    }

    public func pyramid(of owner: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, in graph: borrowing PassGraph) throws(RenderingError) -> MipPyramid {
        try resources(of: owner, for: (width, height, pixelFormat, min(max(levels, 1), MipPyramid.levelCount(width: width, height: height))), in: graph) { allocator throws(RenderingError) in
            try allocator.pyramid(width: width, height: height, pixelFormat: pixelFormat, levels: levels)
        }
    }

    public func pyramid(
        of picture: any MTLTexture, levels: Int = .max, reduction: PyramidReduction = .average, pixelFormat: MTLPixelFormat = .rgba16Float, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let pyramid = try pyramid(of: ImagePyramid.self, width: picture.width, height: picture.height, pixelFormat: pixelFormat, levels: levels, in: graph)
        try EffectLibrary.encode(try ImagePyramid.passes(of: picture, into: pyramid.levels, reduction: reduction), into: &graph)
        return pyramid.texture
    }
}

private final class Prepared<Held: Sendable>: Sendable {
    let held: Held
    let isFilled = Atomic(false)

    init(_ held: Held) { self.held = held }
}
