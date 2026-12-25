internal import Concurrency
internal import Encoding
public import Foundation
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

public struct GPUCommitMetrics: Identifiable, Sendable {
    public let id: Tagged<Self, UInt64>
    public let gpuStartTime: CFTimeInterval
    public let gpuEndTime: CFTimeInterval
    public let error: NSError?
    public let passTimings: [PassTiming]

    public init(id: ID, gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval, error: NSError? = nil, passTimings: [PassTiming] = []) {
        self.id = id
        self.gpuStartTime = gpuStartTime
        self.gpuEndTime = gpuEndTime
        self.error = error
        self.passTimings = passTimings
    }
}

public struct GPUSubmission: Sendable {
    public let id: GPUCommitMetrics.ID
    fileprivate let owner: FrameRing
    fileprivate let result: Deferred<GPUCommitMetrics, RenderingError>

    public func completion() async throws(RenderingError) -> GPUCommitMetrics { try await result.value() }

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
            argumentTables: ArgumentTablePool(device: device), fences: FencePool(device: device))
    }

    fileprivate init(
        index: Int, owner: ObjectIdentifier, allocator: any MTL4CommandAllocator, commandBuffer: any MTL4CommandBuffer, scratch: consuming ScratchArena, argumentTables: consuming ArgumentTablePool,
        fences: consuming FencePool, timestampHeap: (any MTL4CounterHeap)? = nil
    ) {
        self.index = index
        self.owner = owner
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
        self.timestampHeap = timestampHeap
    }

    mutating func resetForReuse() {
        allocator.reset()
        scratch.reset()
        argumentTables.reset()
        fences.reset()
    }
}

public final class FrameRing: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var depth: RingDepth
        public var label: String
        public var scratch: ScratchArena.Configuration
        public var residency: ResidencyLedger.Configuration

        public static let standard = Self()

        public init(depth: RingDepth = .triple, label: String = "MetalPipeline.FrameRing", scratch: ScratchArena.Configuration = .standard, residency: ResidencyLedger.Configuration = .standard) {
            self.depth = depth
            self.label = label
            self.scratch = scratch
            self.residency = residency
        }
    }

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let residency: ResidencyLedger
    public let depth: RingDepth
    private let trimIdleFrames: Int
    let history = FrameHistory()
    let vectors: VectorPreparation
    private let submissions = Mutex(BarrierTracker())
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
        vectors = VectorPreparation(device: device, depth: configuration.depth)
        self.commandQueue = commandQueue
        self.residency = residency
        self.depth = configuration.depth
        self.trimIdleFrames = configuration.scratch.idleFrameRetention
        schedule = FrameSchedule(depth: configuration.depth.rawValue, access: access)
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
        signaling: [QueueEventSignal] = [], encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        try await GPUSubmission.awaitSuccess(of: producers)
        return try await submit(drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, validate: {}, encode: encode)
    }

    func submit(
        drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, waitingFor: [QueueEventWait], signaling: [QueueEventSignal], validate: () throws(RenderingError) -> Void,
        encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        try await recoverFromFault()
        try await waitForEvents(waitingFor)
        let slot = try await acquireSlot()
        return try submit(
            slot, drawable: drawable, presentation: presentation, label: label, signaling: signaling,
            validate: { () throws(RenderingError) in
                try RenderingError.checkCancellation()
                try validate()
            }, encode: encode)
    }

    func waitForEvents(_ waits: [QueueEventWait]) async throws(RenderingError) {
        let pending = waits.filter { !$0.isSatisfied }
        switch pending.count {
        case 0: ()
        default:
            _ = try await pending.concurrentMap(maxConcurrent: pending.count) { wait throws(RenderingError) in
                let signaled = Deferred<Void, RenderingError>()
                wait.event.notify(.shared(), atValue: wait.value) { _, _ in signaled.resolve() }
                let reached: Void? = try await Task.withDeadline(in: wait.timeout, clock: ContinuousClock()) { () async throws(RenderingError) in try await signaled.value() }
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
        encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission? {
        let slot = waitingFor.allSatisfy(\.isSatisfied) ? try tryAcquireSlot() : nil
        switch consume slot {
        case nil: return nil
        case let slot?:
            let target = drawable?()
            switch (drawable, target) {
            case (.some, nil):
                releaseUnusedSlot(slot)
                return nil
            default: return try submit(slot, drawable: target, presentation: presentation, label: label, signaling: signaling, encode: encode)
            }
        }
    }

    private func submit(
        _ slot: consuming FrameSlot, drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, signaling: [QueueEventSignal] = [],
        validate: () throws(RenderingError) -> Void = {}, encode: (inout PassGraph) throws(RenderingError) -> Void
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
            case let slot?: try submit(slot, drawable: drawable, presentation: presentation, label: label, signaling: signaling, tracker: &tracker, validate: validate, encode: encode)
            case nil: preconditionFailure("Submission frame slot is absent")
            }
        }
    }

    private func submit(
        _ slot: consuming FrameSlot, drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, signaling: [QueueEventSignal], tracker: inout BarrierTracker,
        validate: () throws(RenderingError) -> Void, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission {
        let commandBuffer = slot.commandBuffer
        let allocator = slot.allocator
        let owner = slot.owner
        let slotIndex = slot.index
        commandBuffer.label = label
        commandBuffer.beginCommandBuffer(allocator: allocator)
        var workingTracker = tracker
        workingTracker.beginSubmission(completedThrough: schedule.completedThrough.rawValue)
        var graph = PassGraph(
            commandQueue: commandQueue, commandBuffer: commandBuffer, scratch: slot.scratch, argumentTables: slot.argumentTables, fences: slot.fences, tracker: workingTracker, history: history,
            timestampHeap: slot.timestampHeap)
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
            timestampHeap: finished.timestampHeap)
        defer {
            switch slotToStore.take() {
            case let rejected?: releaseUnusedSlot(rejected)
            case nil: ()
            }
        }
        try recording.get()
        try retentions.validateDevice(device)
        try validate()
        let result = Deferred<GPUCommitMetrics, RenderingError>()
        let ticket = try schedule.begin(on: slotIndex) { [self] id, outcome in result.resolve(with: retire(outcome, of: id, retentions: retentions, signals: signaling, measurements: measurements)) }
        switch slotToStore.take() {
        case nil: preconditionFailure("Submission frame slot is absent")
        case var slot?:
            let retired = slot.scratch.trimUnusedSlabs(afterIdleFrames: trimIdleFrames)
            let allocated = slot.scratch.consumeUnregisteredBuffers()
            residency.updatePersistent(adding: allocated.lazy.map { $0 as any MTLAllocation }, removing: retired.lazy.map { $0 as any MTLAllocation })
            store(slot)
        }
        residency.acquireTransient(retentions.allocations)
        tracker = finished.tracker
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { [schedule] feedback in schedule.complete(ticket, with: .init(start: feedback.gpuStartTime, end: feedback.gpuEndTime, error: feedback.error as NSError?)) }
        switch drawable {
        case let drawable?: commandQueue.waitForDrawable(drawable)
        case nil: ()
        }
        commandQueue.commit([commandBuffer], options: options)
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
        return GPUSubmission(id: ticket, owner: self, result: result)
    }

    // --- [COMPLETION]

    public func awaitCompletion(_ submission: GPUSubmission) async throws(RenderingError) -> GPUCommitMetrics {
        switch ObjectIdentifier(submission.owner) {
        case ObjectIdentifier(self): try await submission.completion()
        default: throw .unmet(.sameRing)
        }
    }

    private func retire(
        _ outcome: Result<FrameSchedule.Feedback, RenderingError>, of id: GPUCommitMetrics.ID, retentions: SubmissionRetentions, signals: [QueueEventSignal], measurements: PassMeasurements?
    ) -> Result<GPUCommitMetrics, RenderingError> {
        let metrics = outcome.map { feedback in GPUCommitMetrics(id: id, gpuStartTime: feedback.start, gpuEndTime: feedback.end, passTimings: measurements?.resolve() ?? []) }
        signals.forEach { signal in signal.event.signaledValue = max(signal.event.signaledValue, signal.value) }
        residency.retireTransient(retentions.allocations, inFlightCount: schedule.inFlightCount)
        return metrics
    }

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
