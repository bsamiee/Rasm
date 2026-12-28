internal import Concurrency
internal import Encoding
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import QuartzCore
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum RingDepth: Int, Sendable {
    case double = 2
    case triple = 3
}

public enum DrawablePresentation: Sendable {
    case immediate
    case afterMinimumDuration(CFTimeInterval)
    case manual
}

@MemberwiseInit(.public) public struct GPUCommitMetrics: Identifiable, Sendable {
    public let id: Tagged<Self, UInt64>
    public let gpuStartTime: CFTimeInterval
    public let gpuEndTime: CFTimeInterval
    public var error: NSError? = nil
    public var passTimings: [PassTiming] = []
    public var idleTime: CFTimeInterval = 0

    public var gpuTime: CFTimeInterval { gpuEndTime - gpuStartTime - idleTime }
}

public struct GPUSubmission: Sendable {
    public let id: GPUCommitMetrics.ID
    public let retentions: SubmissionRetentions?
    fileprivate let owner: FrameRing
    fileprivate let result: Deferred<GPUCommitMetrics, RenderingError>
    private var earlier: [GPUCommitMetrics] = []

    fileprivate init(id: GPUCommitMetrics.ID, retentions: SubmissionRetentions?, owner: FrameRing, result: Deferred<GPUCommitMetrics, RenderingError>) {
        self.id = id
        self.retentions = retentions
        self.owner = owner
        self.result = result
    }

    public func completion() async throws(RenderingError) -> GPUCommitMetrics {
        let last = try await result.value()
        let commands = earlier + [last]
        let idleTime = zip(commands, commands.dropFirst()).reduce(0) { idle, pair in idle + max(0, pair.1.gpuStartTime - pair.0.gpuEndTime) }
        return GPUCommitMetrics(
            id: last.id, gpuStartTime: commands[0].gpuStartTime, gpuEndTime: last.gpuEndTime, error: last.error, passTimings: commands.flatMap(\.passTimings), idleTime: idleTime)
    }

    func following(_ commands: [GPUCommitMetrics]) -> Self {
        var submission = self
        submission.earlier = commands
        return submission
    }

    static func awaitSuccess(of producers: [Self]) async throws(RenderingError) {
        switch producers.count {
        case 0: ()
        case 1: _ = try await producers[0].completion()
        case let count: _ = try await producers.concurrentMap(maxConcurrent: count) { producer throws(RenderingError) in try await producer.completion() }
        }
    }
}

struct FrameSlot: ~Copyable, Sendable {
    let index: Int
    let owner: ObjectIdentifier
    let allocator: any MTL4CommandAllocator
    let commandBuffer: any MTL4CommandBuffer
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var fences: FencePool
    var transients: TransientPool
    let timestampHeap: (any MTL4CounterHeap)?

    fileprivate init(index: Int, queue: any MTL4CommandQueue, label: String, scratch: ScratchArena.Configuration) throws(RenderingError) {
        let device = queue.device
        let descriptor = MTL4CommandAllocatorDescriptor()
        descriptor.label = "\(label).Allocator.\(index)"
        let allocator = try RenderingError.bridging(as: { .creationFailed(.commandAllocator(index), $0) }, { try device.makeCommandAllocator(descriptor: descriptor) })
        let commandBuffer =
            switch device.makeCommandBuffer() {
            case let buffer?: buffer
            case nil: throw .unavailable(.commandBuffer(index))
            }
        commandBuffer.label = "\(label).CommandBuffer.\(index)"
        self.init(
            index: index, owner: ObjectIdentifier(queue), allocator: allocator, commandBuffer: commandBuffer, scratch: ScratchArena(device: device, configuration: scratch),
            argumentTables: ArgumentTablePool(device: device), fences: FencePool(device: device), transients: TransientPool(device: device))
    }

    fileprivate init(
        index: Int, owner: ObjectIdentifier, allocator: any MTL4CommandAllocator, commandBuffer: any MTL4CommandBuffer, scratch: consuming ScratchArena, argumentTables: consuming ArgumentTablePool,
        fences: consuming FencePool, transients: consuming TransientPool, timestampHeap: (any MTL4CounterHeap)? = nil
    ) {
        self.index = index
        self.owner = owner
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
        self.transients = transients
        self.timestampHeap = timestampHeap
    }

    mutating func resetForReuse() {
        allocator.reset()
        scratch.reset()
        argumentTables.reset()
        fences.reset()
        transients.reset()
    }
}

public final class FrameRing: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var depth: RingDepth = .triple
        public var label: String = "MetalPipeline.FrameRing"
        public var commandLimit: Duration = .seconds(3)
        public var passLimit: Int = 4_096
        public var scratch: ScratchArena.Configuration = .standard
        public var residency: ResidencyLedger.Configuration = .standard
        public var logState: (any MTLLogState)? = nil

        public static let standard = Self()

        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.depth, lhs.label, lhs.commandLimit, lhs.passLimit, lhs.scratch, lhs.residency) == (rhs.depth, rhs.label, rhs.commandLimit, rhs.passLimit, rhs.scratch, rhs.residency)
                && lhs.logState === rhs.logState
        }
    }

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let residency: ResidencyLedger
    public let depth: RingDepth
    private let passLimit: Int
    private let logState: (any MTLLogState)?
    private let trimIdleFrames: Int
    let history = FrameHistory()
    let vectors: VectorPreparation
    private let submissions = Mutex(BarrierTracker())
    private let programs = AsyncLock()
    private let programsWaiting = Atomic(0)
    private let schedule: FrameSchedule
    private let slots: Mutex<[3 of FrameSlot?]>

    public convenience init(device: any MTLDevice, depth: RingDepth = .triple, label: String = "MetalPipeline.FrameRing") throws(RenderingError) {
        try self.init(device: device, configuration: Configuration(depth: depth, label: label))
    }

    public convenience init(device: any MTLDevice, configuration: Configuration) throws(RenderingError) { try self.init(device: device, configuration: configuration, access: .process) }

    init(device: any MTLDevice, configuration: Configuration, access: GPUAccess) throws(RenderingError) {
        let queueDescriptor = MTL4CommandQueueDescriptor()
        queueDescriptor.label = configuration.label
        let commandQueue: any MTL4CommandQueue =
            switch device {
            case let device where device.supportsFamily(.metal4):
                try RenderingError.bridging(as: { .creationFailed(.commandQueue, $0) }, { try device.makeMTL4CommandQueue(descriptor: queueDescriptor) })
            default: throw .metal4Unsupported
            }
        let residency = try ResidencyLedger(device: device, queue: commandQueue, configuration: configuration.residency)
        let initialSlots = try InlineArray<3, FrameSlot?> { index throws(RenderingError) in
            switch index {
            case ..<configuration.depth.rawValue: try FrameSlot(index: index, queue: commandQueue, label: configuration.label, scratch: configuration.scratch)
            default: nil
            }
        }
        self.device = device
        vectors = VectorPreparation(device: device)
        self.commandQueue = commandQueue
        self.residency = residency
        self.depth = configuration.depth
        passLimit = configuration.passLimit
        logState = configuration.logState
        self.trimIdleFrames = configuration.scratch.idleFrameRetention
        schedule = FrameSchedule(depth: configuration.depth.rawValue, limit: configuration.commandLimit, access: access)
        slots = Mutex(initialSlots)
    }

    public var inFlightCount: Int { schedule.inFlightCount }

    public var faultedSubmissionID: GPUCommitMetrics.ID? { schedule.fault?.first }

    public var needsReplacement: Bool { schedule.fault?.reason == .internal }

    // --- [ACQUISITION]

    func tryAcquireSlot() throws(RenderingError) -> FrameSlot? { try schedule.tryAcquire().map(takeSlot) }

    func acquireSlot() async throws(RenderingError) -> FrameSlot { takeSlot(at: try await schedule.acquire()) }

    private func takeSlot(at index: Int) -> FrameSlot {
        switch slots.withLock({ $0[index].take() }) {
        case nil: preconditionFailure("Frame slot \(index) is in use")
        case var slot?:
            slot.resetForReuse()
            return slot
        }
    }

    private func store(_ slot: consuming FrameSlot) {
        precondition(slot.owner == ObjectIdentifier(commandQueue), "Frame slot belongs to another ring")
        let index = slot.index
        var stored: FrameSlot? = slot
        slots.withLock { $0[index] = stored.take() }
    }

    func releaseUnusedSlot(_ slot: consuming FrameSlot) {
        let index = slot.index
        store(slot)
        schedule.release(index)
    }

    // --- [SUBMISSION]

    public func submit(
        drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [],
        signaling: [QueueEventSignal] = [], retainsResources: Bool = false, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        try await GPUSubmission.awaitSuccess(of: producers)
        try await waitForEvents(waitingFor)
        return try await PipelineWaits.retrying { compiling async throws(RenderingError) in
            try await inTurn { () async throws(RenderingError) in
                try await submit(drawable: drawable, presentation: presentation, label: label, signaling: signaling, validate: {}, ended: { _ in }, retainsResources: retainsResources) {
                    graph throws(RenderingError) in try compiling.collecting { () throws(RenderingError) in try encode(&graph) }
                }
            }
        }
    }

    func inTurn<Value>(_ program: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        programsWaiting.add(1, ordering: .acquiringAndReleasing)
        defer { programsWaiting.subtract(1, ordering: .acquiringAndReleasing) }
        return try await programs.withLock(program)
    }

    func submit(
        drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, signaling: [QueueEventSignal], validate: () throws(RenderingError) -> Void,
        ended: @escaping @Sendable (TimeInterval) -> Void, retainsResources: Bool = false, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        try await recoverFromFault()
        let slot = try await acquireSlot()
        return try submit(
            slot, drawable: drawable, presentation: presentation, label: label, signaling: signaling, ended: ended,
            validate: { () throws(RenderingError) in
                try RenderingError.checkCancellation()
                try validate()
            }, retainsResources: retainsResources, encode: encode)
    }

    func waitingForMemory<Value: Sendable>(_ submit: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await schedule.waitingForMemory(attempts: depth.rawValue, submit)
    }

    func waitForEvents(_ waits: [QueueEventWait]) async throws(RenderingError) {
        let pending = waits.filter { !$0.isSatisfied }
        switch pending.count {
        case 0: ()
        default:
            _ = try await pending.concurrentMap(maxConcurrent: pending.count) { wait throws(RenderingError) in
                let signaled = Deferred<Void, RenderingError>()
                wait.event.notify(.shared(), atValue: wait.value) { _, _ in signaled.resolve() }
                let reached: Void? = try await Task.withDeadline(in: wait.timeout) { () async throws(RenderingError) in try await signaled.value() }
                switch reached {
                case .some: ()
                case nil where wait.isSatisfied: ()
                case nil: throw RenderingError.dependencyTimedOut(wait.value)
                }
            }
        }
    }

    public func trySubmit(
        drawable: (() -> (any CAMetalDrawable)?)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [],
        retainsResources: Bool = false, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission? {
        try trySubmit(drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, ended: { _ in }, retainsResources: retainsResources, encode: encode)
    }

    func trySubmit(
        drawable: (() -> (any CAMetalDrawable)?)?, presentation: DrawablePresentation, label: String?, waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [],
        ended: @escaping @Sendable (TimeInterval) -> Void, retainsResources: Bool = false, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission? {
        let slot = programsWaiting.load(ordering: .acquiring) == 0 && waitingFor.allSatisfy(\.isSatisfied) ? try tryAcquireSlot() : nil
        switch consume slot {
        case nil: return nil
        case let slot?:
            let target = drawable?()
            switch (drawable, target) {
            case (.some, nil):
                releaseUnusedSlot(slot)
                return nil
            default: return try submit(slot, drawable: target, presentation: presentation, label: label, signaling: signaling, ended: ended, retainsResources: retainsResources, encode: encode)
            }
        }
    }

    private func submit(
        _ slot: consuming FrameSlot, drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, signaling: [QueueEventSignal] = [],
        ended: @escaping @Sendable (TimeInterval) -> Void, validate: () throws(RenderingError) -> Void = {}, retainsResources: Bool, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission {
        precondition(slot.owner == ObjectIdentifier(commandQueue), "Frame slot belongs to another ring")
        switch drawable {
        case let target? where target.texture.device !== device:
            releaseUnusedSlot(slot)
            throw .unmet(.sameDevice)
        default: ()
        }
        var pending: FrameSlot? = slot
        return try submissions.withLock { tracker throws(RenderingError) in
            switch pending.take() {
            case let slot?:
                try submit(
                    slot, drawable: drawable, presentation: presentation, label: label, signaling: signaling, ended: ended, tracker: &tracker, validate: validate, retainsResources: retainsResources,
                    encode: encode)
            case nil: preconditionFailure("Submission frame slot is absent")
            }
        }
    }

    private func submit(
        _ slot: consuming FrameSlot, drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, signaling: [QueueEventSignal],
        ended: @escaping @Sendable (TimeInterval) -> Void, tracker: inout BarrierTracker, validate: () throws(RenderingError) -> Void, retainsResources: Bool,
        encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission {
        let commandBuffer = slot.commandBuffer
        let allocator = slot.allocator
        let owner = slot.owner
        let slotIndex = slot.index
        commandBuffer.label = label
        let options = MTL4CommandBufferOptions()
        options.logState = logState
        commandBuffer.beginCommandBuffer(allocator: allocator, options: options)
        var workingTracker = tracker
        workingTracker.beginSubmission(completedThrough: schedule.completedThrough.rawValue)
        var graph = PassGraph(
            commandQueue: commandQueue, commandBuffer: commandBuffer, scratch: slot.scratch, argumentTables: slot.argumentTables, fences: slot.fences, transients: slot.transients,
            tracker: workingTracker, history: history, timestampHeap: slot.timestampHeap, passLimit: passLimit)
        let recording = Result { () throws(RenderingError) in
            try validate()
            try encode(&graph)
        }
        commandBuffer.endCommandBuffer()
        let finished = graph.finish()
        let retentions = finished.retentions
        let measurements = finished.measurements
        var slotToStore: FrameSlot? = FrameSlot(
            index: slotIndex, owner: owner, allocator: allocator, commandBuffer: commandBuffer, scratch: finished.scratch, argumentTables: finished.argumentTables, fences: finished.fences,
            transients: finished.transients, timestampHeap: finished.timestampHeap)
        defer {
            switch slotToStore.take() {
            case var rejected?:
                rejected.scratch.discardUnregisteredBuffers()
                rejected.transients.discardUnregistered()
                releaseUnusedSlot(rejected)
            case nil: ()
            }
        }
        try recording.get()
        try retentions.validateDevice(device)
        try validate()
        try residency.acquireTransient(retentions.allocations)
        let result = Deferred<GPUCommitMetrics, RenderingError>()
        let ticket = try schedule.begin(
            on: slotIndex,
            answer: { id, outcome in
                let metrics = outcome.map { GPUCommitMetrics(id: id, gpuStartTime: $0.start, gpuEndTime: $0.end, passTimings: measurements?.resolve() ?? []) }
                switch metrics {
                case .success(let metrics): ended(metrics.gpuEndTime - metrics.gpuStartTime)
                case .failure: ()
                }
                result.resolve(with: metrics)
            }, signal: { signaling.forEach { signal in signal.event.signaledValue = max(signal.event.signaledValue, signal.value) } },
            retire: { [self] in withExtendedLifetime(retentions) { residency.retireTransient(retentions.allocations, inFlightCount: inFlightCount) } })
        switch slotToStore.take() {
        case nil: preconditionFailure("Submission frame slot is absent")
        case var slot?:
            let retired = slot.scratch.trimUnusedSlabs(afterIdleFrames: trimIdleFrames)
            let allocated = slot.scratch.consumeUnregisteredBuffers()
            let idle = slot.transients.trimUnused(afterIdleFrames: trimIdleFrames)
            residency.updatePersistent(adding: allocated.map { $0 as any MTLAllocation } + slot.transients.consumeUnregistered(), removing: retired.map { $0 as any MTLAllocation } + idle)
            store(slot)
        }
        tracker = finished.tracker
        let commit = MTL4CommitOptions()
        commit.addFeedbackHandler { [schedule] feedback in schedule.complete(ticket, with: .init(start: feedback.gpuStartTime, end: feedback.gpuEndTime, error: feedback.error as NSError?)) }
        switch drawable {
        case let drawable?: commandQueue.waitForDrawable(drawable)
        case nil: ()
        }
        commandQueue.commit([commandBuffer], options: commit)
        finished.submittedHistory.values.forEach { $0() }
        switch drawable {
        case let drawable?:
            commandQueue.signalDrawable(drawable)
            switch presentation {
            case .immediate: drawable.present()
            case .afterMinimumDuration(let duration): drawable.present(afterMinimumDuration: duration)
            case .manual: ()
            }
        case nil: ()
        }
        let captured: SubmissionRetentions? =
            switch retainsResources {
            case true: retentions
            case false: nil
            }
        return GPUSubmission(id: ticket, retentions: captured, owner: self, result: result)
    }

    // --- [COMPLETION]

    public func awaitCompletion(_ submission: GPUSubmission) async throws(RenderingError) -> GPUCommitMetrics {
        switch ObjectIdentifier(submission.owner) {
        case ObjectIdentifier(self): try await submission.completion()
        default: throw .unmet(.sameRing)
        }
    }

    func drained() async throws(RenderingError) { try await schedule.drained() }

    public func recoverFromFault() async throws(RenderingError) {
        try await schedule.settled()
        try submissions.withLock { tracker throws(RenderingError) in
            switch try schedule.clearFault() {
            case false: ()
            case true:
                tracker.discardHistory()
                history.removeAll()
                residency.flushPendingTransientReleases()
            }
        }
    }
}
