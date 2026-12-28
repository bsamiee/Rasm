internal import Algorithms
internal import ConcurrencyExtras
public import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    fileprivate final class Progress: Sendable {
        struct Origin: Sendable {
            let memory: [any MTLAllocation]
            let extent: [Int]
            let last: SimulationStep
        }

        private struct Position {
            var timeline: SimulationClock.Timeline
            var missed: Double?
            var time = 0.0
            var frame = -Double.infinity
        }

        private struct Reached {
            var submitted: Position
            var recorded: Position
            var origin: Origin?
            var clock = SimulationClock()
            var taken = 0
        }

        private let reached: Mutex<Reached>

        init(room: Int, origin: Origin?) {
            let start = Position(timeline: SimulationClock.Timeline(room: room))
            reached = Mutex(Reached(submitted: start, recorded: start, origin: origin))
        }

        func origin(in memory: [any MTLAllocation], over extent: [Int]) -> Origin? {
            reached.withLock { held in held.origin ?? held.submitted.timeline.last.map { last in Origin(memory: memory, extent: extent, last: last) } }
        }

        func begin(
            at time: Double, of frame: Double, by clock: SimulationClock, isRecorded: Bool
        ) -> (timeline: SimulationClock.Timeline, origin: Origin?, back: Double?, owed: Double, taken: Int) {
            reached.withLock { held in
                let before = isRecorded ? held.recorded : held.submitted
                held.recorded = before
                held.recorded.time = isRecorded ? max(before.time, time) : time
                held.recorded.frame = frame
                held.taken = isRecorded ? held.taken : 0
                held.clock = clock
                let owed = held.submitted.timeline.owed(at: held.submitted.time, by: clock)
                return (before.timeline, before.timeline.last == nil ? held.origin : nil, frame < before.frame ? frame : nil, owed, held.taken)
            }
        }

        func record(_ timeline: SimulationClock.Timeline, taking step: SimulationStep? = nil, missesInput: Bool = false) {
            reached.withLock { held in
                let last = timeline.last?.time ?? 0
                let missed = held.recorded.missed ?? (missesInput ? last : nil)
                held.recorded.timeline = timeline
                held.recorded.missed = missed.flatMap { missed in missed <= last ? missed : nil }
                held.taken += step.map { step in step.index > 0 ? 1 : 0 } ?? 0
            }
        }

        func submit() {
            reached.withLock { held in
                held.submitted = held.recorded
                held.origin = held.recorded.timeline.last == held.origin?.last ? held.origin : nil
            }
        }

        func isExact(at time: Double) -> Bool { reached.withLock { held in held.recorded.timeline.isExact(at: time, by: held.clock, missing: held.recorded.missed) } }

        var isBehind: Bool { reached.withLock { held in held.submitted.timeline.owed(at: held.submitted.time, by: held.clock) > 0 } }

        func next(before time: Double) -> Double? {
            reached.withLock { held in held.submitted.timeline.next(before: time, by: held.clock, isBack: time < held.submitted.frame, missing: held.submitted.missed) }
        }
    }

    private struct Evolution<State: Sendable>: Sendable {
        let identity: [ConcurrencyExtras.AnyHashableSendable]
        let extent: [Int]
        let state: State
        let memory: [any MTLAllocation]
        let kept: [[any MTLAllocation]]
        let progress: Progress
    }

    public final class Allocator: Sendable {
        public let device: any MTLDevice
        private let recorded = Mutex<SubmissionRetentions?>(.init())
        private let continued = Mutex<[any MTLAllocation]>([])

        fileprivate init(device: any MTLDevice) { self.device = device }

        public fileprivate(set) var earlier: [any MTLAllocation] {
            get { continued.withLock(\.self) }
            set { continued.withLock { memory in memory = newValue } }
        }

        public func track(_ allocation: any MTLAllocation) { recorded.withLock { $0?.allocations.append(allocation) } }

        public func track(_ allocations: some Sequence<any MTLAllocation>) {
            let retentions = SubmissionRetentions(allocations: Array(allocations))
            recorded.withLock { $0?.allocations.append(contentsOf: retentions.allocations) }
        }

        public func texture(
            width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
        ) throws(RenderingError) -> any MTLTexture {
            let built = try ComputeEffectSession.texture(on: device, width: width, height: height, pixelFormat: pixelFormat, label: label, depth: depth, slices: slices, levels: levels, usage: usage)
            track(built)
            return built
        }

        public func pyramid(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int = .max) throws(RenderingError) -> MipPyramid {
            let built = try MipPyramid(width: width, height: height, pixelFormat: pixelFormat, levels: count, on: device)
            track(built.texture)
            return built
        }

        public func buffer<Element: BitwiseCopyable>(of type: Element.Type, count: Int, options: MTLResourceOptions = .storageModePrivate, label: String? = nil) throws(RenderingError) -> any MTLBuffer
        {
            let built = try device.buffer(of: type, count: count, options: options, label: label)
            track(built)
            return built
        }

        public func buffer(copying value: borrowing some BitwiseCopyable, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
            let built = try device.buffer(copying: value, label: label)
            track(built)
            return built
        }

        public func buffer<Element: BitwiseCopyable>(copying values: Span<Element>, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
            let built = try device.buffer(copying: values, label: label)
            track(built)
            return built
        }

        public func seedArguments(_ grids: MTLSize..., label: String, threadsPerThreadgroup: MTLSize? = nil) throws(RenderingError) -> any MTLBuffer {
            try RenderingError.require(!grids.isEmpty, .parameters)
            let limit = device.maxThreadsPerThreadgroup
            let records = try grids.map { grid throws(RenderingError) -> MTLDispatchThreadsIndirectArguments in
                let group = threadsPerThreadgroup ?? MTLSize(width: min(grid.width, 32, limit.width), height: min(grid.height, 8, limit.height), depth: 1)
                try RenderingError.require(
                    group.width > 0 && group.height > 0 && group.depth > 0 && group.width <= limit.width && group.height <= limit.height && group.depth <= limit.depth, .parameters)
                return switch (UInt32(exactly: grid.width), UInt32(exactly: grid.height), UInt32(exactly: grid.depth)) {
                case (let width?, let height?, let depth?) where width > 0 && height > 0 && depth > 0:
                    MTLDispatchThreadsIndirectArguments(threadsPerGrid: (width, height, depth), threadsPerThreadgroup: (UInt32(group.width), UInt32(group.height), UInt32(group.depth)))
                default: throw .unmet(.parameters)
                }
            }
            return try buffer(copying: records.span, label: label)
        }

        fileprivate var memory: [any MTLAllocation] { recorded.withLock { $0?.allocations ?? [] } }

        fileprivate func seal() -> SubmissionRetentions { recorded.withLock { $0.take() ?? SubmissionRetentions() } }
    }

    private struct ResourceSlot: Hashable {
        let scope: [ConcurrencyExtras.AnyHashableSendable]
        let effect: ObjectIdentifier
    }

    private struct CachedEntry {
        let key: [ConcurrencyExtras.AnyHashableSendable]
        let value: any Sendable
        let retentions: SubmissionRetentions

        func resolve<Value: Sendable>(key: [ConcurrencyExtras.AnyHashableSendable], as _: Value.Type) -> (value: Value, retentions: SubmissionRetentions)? {
            self.key == key ? (value as? Value).map { ($0, retentions) } : nil
        }
    }

    private struct State {
        var queue: (any MTL4CommandQueue)?
        var revision: UInt64 = 0
        var epoch: UInt64 = 0
        var isResident = false
        var history = 0
        var resources: [ResourceSlot: CachedEntry] = [:]
        var evolved: [(scope: [ConcurrencyExtras.AnyHashableSendable], progress: Progress)] = []
        var needsFrame = false
        var frame: Double?
        var missesInput = false

        var residentRoots: [ObjectIdentifier: any MTLAllocation] {
            isResident ? ResidencyLedger.roots(of: resources.values.lazy.flatMap(\.retentions.allocations)).keyed(by: ObjectIdentifier.init) : [:]
        }

        func requireQueue(_ queue: any MTL4CommandQueue, device: any MTLDevice) throws(RenderingError) {
            try RenderingError.require((self.queue ?? queue) === queue && queue.device === device, .sameRing)
        }

        mutating func evict(scope: [ConcurrencyExtras.AnyHashableSendable]) {
            epoch &+= 1
            resources = resources.filter { slot, _ in !slot.scope.starts(with: scope) }
            evolved = evolved.filter { entry in !entry.scope.starts(with: scope) }
        }
    }

    private final class Storage: Sendable {
        let ring: FrameRing?
        let held: Mutex<State>

        init(ring: FrameRing?) {
            self.ring = ring
            held = Mutex(State(queue: ring?.commandQueue))
        }

        deinit { held.withLock { state in change(&state) { $0.isResident = false } } }

        func change(_ state: inout State, _ edit: (inout State) -> Void) {
            let before = state.residentRoots
            edit(&state)
            let after = state.residentRoots
            let owner = ObjectIdentifier(self)
            ring?.residency.updatePersistent(adding: after.lazy.filter { before[$0.key] == nil }.map(\.value), removing: before.lazy.filter { after[$0.key] == nil }.map(\.value), owner: owner)
            ring?.residency.setRequested(!after.isEmpty, owner: owner)
        }
    }

    private static let mostKept = 64

    public let device: any MTLDevice
    private let storage: Storage
    private let scope: [ConcurrencyExtras.AnyHashableSendable]

    public convenience init(device: any MTLDevice) { self.init(device: device, storage: Storage(ring: nil), scope: []) }

    public convenience init(ring: FrameRing) { self.init(device: ring.device, storage: Storage(ring: ring), scope: []) }

    private init(device: any MTLDevice, storage: Storage, scope: [ConcurrencyExtras.AnyHashableSendable]) {
        self.device = device
        self.storage = storage
        self.scope = scope
    }

    public func instance(_ id: some Hashable & Sendable) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, scope: scope + [ConcurrencyExtras.AnyHashableSendable(id)]) }

    public var shared: ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, scope: []) }

    public var isResident: Bool {
        get { storage.held.withLock(\.isResident) }
        set { storage.held.withLock { state in storage.change(&state) { $0.isResident = newValue } } }
    }

    public var needsFrame: Bool {
        get { storage.held.withLock(\.needsFrame) }
        set { storage.held.withLock { state in state.needsFrame = newValue } }
    }

    public var history: Int {
        get { storage.held.withLock(\.history) }
        set { storage.held.withLock { state in state.history = max(0, newValue) } }
    }

    // --- [RESOURCES]

    public func resources<each Key: Hashable & Sendable, Value: Sendable>(
        of effect: Any.Type, for key: (repeat each Key), in graph: borrowing PassGraph, make: (Allocator) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let signature = Self.signature(of: repeat each key)
        let slot = ResourceSlot(scope: scope, effect: ObjectIdentifier(effect))
        let queue = graph.commandQueue
        let revision = graph.historyRevision
        let reservation = try storage.held.withLock { state throws(RenderingError) in
            try state.requireQueue(queue, device: device)
            switch state.revision {
            case let previous where previous > revision: throw .cancelled
            case revision: ()
            default:
                storage.change(&state) { $0.evict(scope: []) }
                state.revision = revision
            }
            state.queue = queue
            let entry = state.resources[slot]
            return (epoch: state.epoch, prior: entry?.key, hit: entry?.resolve(key: signature, as: Value.self))
        }
        switch reservation.hit {
        case let hit?:
            graph.retainAllocations(hit.retentions)
            return hit.value
        case nil:
            let allocator = Allocator(device: device)
            let value = try make(allocator)
            let built = (value: value, retentions: allocator.seal())
            let currentRevision = graph.historyRevision
            let retained = try storage.held.withLock { state throws(RenderingError) -> (value: Value, retentions: SubmissionRetentions) in
                switch (state.epoch, currentRevision) {
                case (reservation.epoch, revision): ()
                default: throw .cancelled
                }
                try state.requireQueue(queue, device: device)
                let entry = state.resources[slot]
                switch entry?.resolve(key: signature, as: Value.self) {
                case let winner?: return winner
                case nil where entry?.key != reservation.prior: return built
                case nil:
                    storage.change(&state) { $0.resources[slot] = CachedEntry(key: signature, value: built.value, retentions: built.retentions) }
                    return built
                }
            }
            graph.retainAllocations(retained.retentions)
            return retained.value
        }
    }

    private static func signature<each Key: Hashable & Sendable>(of key: repeat each Key) -> [ConcurrencyExtras.AnyHashableSendable] {
        var values = [ConcurrencyExtras.AnyHashableSendable(ObjectIdentifier((repeat each Key).self))]
        repeat values.append(ConcurrencyExtras.AnyHashableSendable(each key))
        return values
    }

    public func pyramid(of effect: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, in graph: borrowing PassGraph) throws(RenderingError) -> MipPyramid {
        try resources(of: effect, for: (width, height, pixelFormat, min(max(levels, 1), MipPyramid.levelCount(width: width, height: height))), in: graph) { allocator throws(RenderingError) in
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

    // --- [TIME]

    public func evolve<each Key: Hashable & Sendable, State: Sendable>(
        _ owner: Any.Type, for key: (repeat each Key), over extent: [Int] = [], keeping parts: [Int] = [], clock: SimulationClock, to time: Double,
        into graph: inout PassGraph, make: (Allocator) throws(RenderingError) -> State, step: (State, SimulationStep, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> (state: State, last: SimulationStep, share: Double) {
        try RenderingError.require(clock.isValid && time.isFinite, .parameters)
        let identity = Self.signature(of: repeat each key)
        let slot = ResourceSlot(scope: scope, effect: ObjectIdentifier(owner))
        let revision = graph.historyRevision
        let (prior, history, frame) = storage.held.withLock { state in (state.revision == revision ? state.resources[slot]?.value as? Evolution<State> : nil, state.history, state.frame) }
        let earlier = prior.flatMap { prior in prior.identity == identity && !prior.memory.isEmpty ? prior.progress.origin(in: prior.memory, over: prior.extent) : nil }
        let evolution = try resources(of: owner, for: (identity, extent, parts, history), in: graph) { allocator throws(RenderingError) -> Evolution<State> in
            allocator.earlier = earlier.flatMap { earlier in earlier.extent == extent ? earlier.memory : nil } ?? []
            let state = try make(allocator)
            allocator.earlier = []
            let memory = allocator.memory
            let bytes = memory.reduce(0) { total, allocation in total + allocation.allocatedSize }
            let kept = try (0..<(bytes > 0 ? min(history / bytes, Self.mostKept) : 0)).map { _ throws(RenderingError) -> [any MTLAllocation] in
                let first = allocator.memory.count
                _ = try make(allocator)
                return Array(allocator.memory.dropFirst(first))
            }
            return Evolution(identity: identity, extent: extent, state: state, memory: memory, kept: kept, progress: Progress(room: kept.count, origin: memory.isEmpty ? nil : earlier))
        }
        let progress = evolution.progress
        let isRecorded = graph.isPrepared(progress)
        let isFirst = !graph.isPrepared(storage)
        let turn = progress.begin(at: time, of: frame ?? time, by: clock, isRecorded: isRecorded)
        storage.held.withLock { state in
            state.evolved = (isFirst ? [] : state.evolved) + (isRecorded ? [] : [(scope: scope, progress: progress)])
            state.frame = frame ?? time
        }
        defer { storage.held.withLock { state in state.frame = frame } }
        graph.onSubmission(of: storage) { [storage] in withExtendedLifetime(storage) {} }
        graph.onSubmission(of: progress) { progress.submit() }
        let start = try turn.origin.map { origin throws(RenderingError) -> SimulationClock.Timeline in
            let first = [SimulationStep(index: 0, time: origin.last.time, seconds: 0), SimulationStep(index: 1, time: origin.last.time, seconds: 1 / clock.stepsPerSecond)]
            _ = try (origin.extent == extent ? [] : first).map { next throws(RenderingError) in try step(evolution.state, next, &graph) }
            try Self.copy(origin.memory, to: evolution.memory, into: &graph)
            return turn.timeline.reaching(origin.last)
        } ?? turn.timeline
        progress.record(start, missesInput: turn.origin != nil)
        let moves = start.moves(to: time, by: clock, back: turn.back, owing: turn.owed, taken: turn.taken)
        _ = try moves.map { move, timeline throws(RenderingError) in
            switch move {
            case .restore(let slot):
                try Self.copy(evolution.kept[slot], to: evolution.memory, into: &graph)
                progress.record(timeline)
            case .take(let next):
                let missesInput = try missingInput { () throws(RenderingError) in try step(evolution.state, next, &graph) }
                progress.record(timeline, taking: next, missesInput: missesInput)
            case .keep(let slot):
                try Self.copy(evolution.memory, to: evolution.kept[slot], into: &graph)
                progress.record(timeline)
            }
        }
        let reached = moves.last?.timeline ?? start
        let isExact = progress.isExact(at: time)
        storage.held.withLock { state in state.missesInput = state.missesInput || !isExact }
        return (evolution.state, reached.last ?? SimulationStep(index: 0, time: time, seconds: 0), reached.share(at: time, by: clock))
    }

    private func missingInput(_ step: () throws(RenderingError) -> Void) throws(RenderingError) -> Bool {
        let outer = storage.held.withLock { state in exchange(&state.missesInput, with: false) }
        defer { storage.held.withLock { state in state.missesInput = outer } }
        try step()
        return storage.held.withLock(\.missesInput)
    }

    private static func copy(_ sources: [any MTLAllocation], to targets: [any MTLAllocation], into graph: inout PassGraph) throws(RenderingError) {
        func label(of allocation: any MTLAllocation) -> String? { (allocation as? any MTLResource)?.label }
        let held = Dictionary(grouping: sources, by: label)
        let pairs = Dictionary(grouping: targets, by: label).flatMap { label, targets in zip(held[label] ?? [], targets) }.filter { source, target in source !== target }
        let usages = pairs.flatMap { source, target in [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: target, access: .write(stages: .blit))] }
        try graph.computePass(label: "Effects.Simulation.copy", usages: usages) { scope throws(RenderingError) in
            pairs.forEach { source, target in
                switch (source, target) {
                case (let source as any MTLBuffer, let target as any MTLBuffer) where source.length == target.length:
                    scope.encoder.copy(sourceBuffer: source, sourceOffset: 0, destinationBuffer: target, destinationOffset: 0, size: source.length)
                case (let source as any MTLTexture, let target as any MTLTexture) where source.pixelFormat == target.pixelFormat:
                    let (width, height, depth) = (min(source.width, target.width), min(source.height, target.height), min(source.depth, target.depth))
                    product(0..<min(source.mipmapLevelCount, target.mipmapLevelCount), 0..<min(source.arrayLength, target.arrayLength)).forEach { level, slice in
                        scope.encoder.copy(
                            sourceTexture: source, sourceSlice: slice, sourceLevel: level, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                            sourceSize: MTLSize(width: max(1, width >> level), height: max(1, height >> level), depth: max(1, depth >> level)), destinationTexture: target, destinationSlice: slice,
                            destinationLevel: level, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                    }
                default: ()
                }
            }
        }
    }

    // --- [EXPORT]

    private var evolved: [Progress] { storage.held.withLock { state in state.evolved.compactMap { entry in entry.scope.starts(with: scope) ? entry.progress : nil } } }

    public var isBehind: Bool { needsFrame || evolved.contains(where: \.isBehind) }

    public func nextStep(before time: Double) -> Double? { evolved.compactMap { progress in progress.next(before: time) }.min() }

    @discardableResult public func render<Value, Failure: Error>(_ frame: EffectFrame, _ submit: (EffectFrame) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let first = nextStep(before: frame.context.time) ?? frame.context.time
        var shown = (time: first, value: try await submit(frame.at(first)))
        while let next = try await following(shown.time, to: frame, submit) { shown = next }
        return shown.value
    }

    private func following<Value, Failure: Error>(
        _ shown: Double, to frame: EffectFrame, _ submit: (EffectFrame) async throws(Failure) -> Value
    ) async throws(Failure) -> (time: Double, value: Value)? {
        switch nextStep(before: frame.context.time) ?? (shown == frame.context.time ? nil : frame.context.time) {
        case let time?: (time, try await submit(frame.at(time)))
        case nil: nil
        }
    }

    public func reset() {
        storage.held.withLock { state in
            storage.change(&state) { $0.evict(scope: scope) }
            (state.queue, state.revision) = scope.isEmpty ? (storage.ring?.commandQueue, 0) : (state.queue, state.revision)
        }
    }

    // --- [ALLOCATION]

    public func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        try Self.texture(on: device, width: width, height: height, pixelFormat: pixelFormat, label: label, depth: depth, slices: slices, levels: levels, usage: usage)
    }

    private static func texture(
        on device: any MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int?, slices: Int?, levels: Int, usage: MTLTextureUsage
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.textureType = depth != nil ? .type3D : slices != nil ? .type2DArray : .type2D
        descriptor.depth = depth ?? 1
        descriptor.arrayLength = slices ?? 1
        descriptor.mipmapLevelCount = levels
        descriptor.usage = usage
        descriptor.storageMode = .private
        return try device.texture(descriptor, label: label)
    }
}
