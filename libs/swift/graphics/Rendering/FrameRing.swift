internal import DequeModule
public import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
public import QuartzCore
internal import Synchronization
public import Tagged
internal import Concurrency

// --- [MODELS] --------------------------------------------------------------------------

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
    fileprivate let result: Deferred<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>>

    public func completion() async throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics {
        let outcome = try await DomainError<MetalPipelineReason>.catching(subject: "FrameRing", as: { (_: CancellationError) in .cancelled }, result.wait)
        return try outcome.get()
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

    fileprivate init(index: Int, queue: any MTL4CommandQueue, label: String) throws(DomainError<MetalPipelineReason>) {
        let device = queue.device
        let allocator =
            switch device.makeCommandAllocator() {
            case let allocator?: allocator
            case nil: throw .init(subject: label, reason: .resourceCreationFailed("MTL4CommandAllocator[\(index)]"))
            }
        let commandBuffer =
            switch device.makeCommandBuffer() {
            case let buffer?: buffer
            case nil: throw .init(subject: label, reason: .resourceCreationFailed("MTL4CommandBuffer[\(index)]"))
            }
        self.init(
            index: index, owner: ObjectIdentifier(queue), allocator: allocator, commandBuffer: commandBuffer, scratch: ScratchArena(device: device), argumentTables: ArgumentTablePool(device: device),
            fences: FencePool(device: device))
    }

    fileprivate init(
        index: Int, owner: ObjectIdentifier, allocator: any MTL4CommandAllocator, commandBuffer: any MTL4CommandBuffer, scratch: consuming ScratchArena, argumentTables: consuming ArgumentTablePool,
        fences: consuming FencePool
    ) {
        self.index = index
        self.owner = owner
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
    }

    mutating func resetForReuse() {
        allocator.reset()
        scratch.reset()
        argumentTables.reset()
        fences.reset()
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class FrameRing: Sendable {
    // --- [STATE]

    private struct Feedback {
        let start: CFTimeInterval
        let end: CFTimeInterval
        let error: NSError?
    }

    private enum SubmissionEvent {
        case signaled
        case metalFeedback(Feedback)
        case reportedFeedback(Feedback)
    }

    private enum SubmissionProgress {
        case committed, signaled
        case awaitingSignal(Feedback), complete(Feedback)

        var isComplete: Bool {
            switch self {
            case .complete: true
            case .committed, .signaled, .awaitingSignal: false
            }
        }
    }

    private struct InFlightSubmission {
        let id: GPUCommitMetrics.ID
        let slotIndex: Int
        let retentions: SubmissionRetentions
        let measurements: PassMeasurements?
        let result: Deferred<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>>
        var progress = SubmissionProgress.committed
        var reportedFeedback: Feedback?

        mutating func receive(_ event: SubmissionEvent) -> NSError? {
            switch (progress, event) {
            case (.committed, .signaled): progress = .signaled
            case (.awaitingSignal(let feedback), .signaled): progress = .complete(feedback)
            case (.committed, .metalFeedback(let feedback)):
                progress = feedback.error == nil ? .awaitingSignal(feedback) : .complete(feedback)
                return feedback.error
            case (.signaled, .metalFeedback(let feedback)):
                progress = .complete(feedback)
                return feedback.error
            case (.committed, .reportedFeedback(let feedback)), (.signaled, .reportedFeedback(let feedback)):
                switch reportedFeedback {
                case nil:
                    reportedFeedback = feedback
                    return feedback.error
                case .some: break
                }
            case (.signaled, .signaled), (.awaitingSignal, .metalFeedback), (.awaitingSignal, .reportedFeedback), (.complete, _): break
            }
            return nil
        }

        func completion(faultedAt fault: GPUCommitMetrics.ID?) -> Result<Feedback, DomainError<MetalPipelineReason>> {
            switch progress {
            case .complete(let native):
                let feedback = reportedFeedback ?? native
                let error = (native.error ?? feedback.error).map { MetalPipelineReason.submissionFailed(id, $0) } ?? fault.flatMap { first in id > first ? .ringFaulted(first) : nil }
                return switch error {
                case let error?: .failure(.init(subject: "FrameRing", reason: error))
                case nil: .success(feedback)
                }
            case .committed, .signaled, .awaitingSignal: preconditionFailure("Retiring a frame before its GPU work completes")
            }
        }
    }

    private struct CapacityWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>
    }

    private enum SlotOffer {
        case available, assigned(Int, to: CapacityWaiter)

        func resumeWaiter() {
            switch self {
            case .assigned(let index, let waiter): waiter.continuation.resume(returning: .success(index))
            case .available: break
            }
        }
    }

    private enum SlotClaim: ~Copyable { case acquired(FrameSlot), rejected(DomainError<MetalPipelineReason>, returning: SlotOffer) }

    private struct RingFault {
        var firstSubmission: GPUCommitMetrics.ID
        let drained = Deferred<Void>()
    }

    private struct RingState: ~Copyable {
        var slots: [3 of FrameSlot?]
        var availableIndices: Deque<Int>
        var capacityWaiters: Deque<CapacityWaiter> = []
        var inFlight: Deque<InFlightSubmission> = []
        var nextSubmissionID: GPUCommitMetrics.ID = 0
        var fault: RingFault?

        mutating func takeSlot(at index: Int) -> FrameSlot {
            switch slots[index].take() {
            case let slot?: slot
            case nil: preconditionFailure("Reserved frame slot is absent")
            }
        }

        mutating func offerSlot(_ index: Int) -> SlotOffer {
            switch capacityWaiters.popFirst() {
            case let waiter?: return .assigned(index, to: waiter)
            case nil:
                availableIndices.append(index)
                return .available
            }
        }

        mutating func register(_ waiter: CapacityWaiter, cancelled: Bool) -> Result<Int, DomainError<MetalPipelineReason>>? {
            switch (fault, cancelled) {
            case (let fault?, _): return .failure(.init(subject: "FrameRing", reason: .ringFaulted(fault.firstSubmission)))
            case (nil, true): return .failure(.init(subject: "FrameRing", reason: .cancelled))
            case (nil, false):
                switch availableIndices.popFirst() {
                case let index?: return .success(index)
                case nil:
                    capacityWaiters.append(waiter)
                    return nil
                }
            }
        }

        mutating func claimSlot(at index: Int, cancelled: Bool) -> SlotClaim {
            switch (cancelled, fault) {
            case (true, _): .rejected(.init(subject: "FrameRing", reason: .cancelled), returning: offerSlot(index))
            case (false, let fault?): .rejected(.init(subject: "FrameRing", reason: .ringFaulted(fault.firstSubmission)), returning: offerSlot(index))
            case (false, nil): .acquired(takeSlot(at: index))
            }
        }

        mutating func fault(at ticket: GPUCommitMetrics.ID) -> Deque<CapacityWaiter> {
            switch fault {
            case let fault?:
                self.fault?.firstSubmission = min(fault.firstSubmission, ticket)
                return []
            case nil:
                fault = RingFault(firstSubmission: ticket)
                return exchange(&capacityWaiters, with: [])
            }
        }
    }

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    private let completionEvent: any MTLSharedEvent
    public let residency: ResidencyLedger
    public let depth: RingDepth
    let history = FrameHistory()
    private let listener = MTLSharedEventListener()
    private let nextWaiterID = Atomic<UInt64>(0)
    private let submissions = Mutex(BarrierTracker())
    private let state: Mutex<RingState>

    public init(device: any MTLDevice, depth: RingDepth = .triple, label: String = "MetalPipeline.FrameRing") throws(DomainError<MetalPipelineReason>) {
        guard device.supportsFamily(.metal4) else { throw .init(subject: label, reason: .metal4Unsupported) }
        let queueDescriptor = MTL4CommandQueueDescriptor()
        queueDescriptor.label = label
        let commandQueue = try DomainError<MetalPipelineReason>.catching(subject: label, as: { (error: any Error) in .resourceCreationFailed("MTL4CommandQueue: \(error.localizedDescription)") }) {
            try device.makeMTL4CommandQueue(descriptor: queueDescriptor)
        }
        let completionEvent =
            switch device.makeSharedEvent() {
            case let event?: event
            case nil: throw .init(subject: label, reason: .resourceCreationFailed("MTLSharedEvent"))
            }
        let residency = try ResidencyLedger(device: device, queue: commandQueue)
        let initialSlots = try InlineArray<3, FrameSlot?> { index throws(DomainError<MetalPipelineReason>) in
            switch index {
            case ..<depth.rawValue: try FrameSlot(index: index, queue: commandQueue, label: label)
            default: nil
            }
        }
        self.device = device
        self.commandQueue = commandQueue
        self.completionEvent = completionEvent
        self.residency = residency
        self.depth = depth
        var ringState = RingState(slots: initialSlots, availableIndices: Deque(0..<depth.rawValue))
        ringState.inFlight.reserveCapacity(depth.rawValue)
        self.state = Mutex(ringState)
    }

    // --- [ACQUISITION]

    public var inFlightCount: Int { state.withLock { held in held.inFlight.count } }

    public var faultedSubmissionID: GPUCommitMetrics.ID? { state.withLock { held in held.fault?.firstSubmission } }

    func tryAcquireSlot() throws(DomainError<MetalPipelineReason>) -> FrameSlot? {
        var slot: FrameSlot? = try state.withLock { held throws(DomainError<MetalPipelineReason>) in
            switch held.fault {
            case let fault?: throw .init(subject: "FrameRing", reason: .ringFaulted(fault.firstSubmission))
            case nil:
                switch held.availableIndices.popFirst() {
                case let index?: return held.takeSlot(at: index)
                case nil: return nil
                }
            }
        }
        slot?.resetForReuse()
        return slot
    }

    func acquireSlot() async throws(DomainError<MetalPipelineReason>) -> FrameSlot {
        try DomainError<MetalPipelineReason>.catching(subject: "FrameRing", as: { (_: any Error) in .cancelled }, Task.checkCancellation)
        return switch try tryAcquireSlot() {
        case let slot?: slot
        case nil: try await waitForSlot()
        }
    }

    private func waitForSlot() async throws(DomainError<MetalPipelineReason>) -> FrameSlot {
        let waiterID = nextWaiterID.add(1, ordering: .relaxed).newValue
        let outcome: Result<Int, DomainError<MetalPipelineReason>> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let registration = state.withLock { held in held.register(CapacityWaiter(id: waiterID, continuation: continuation), cancelled: Task.isCancelled) }
                switch registration {
                case let immediate?: continuation.resume(returning: immediate)
                case nil: break
                }
            }
        } onCancel: {
            let cancelled = state.withLock { held -> CapacityWaiter? in
                switch held.capacityWaiters.firstIndex(where: { $0.id == waiterID }) {
                case let index?: held.capacityWaiters.remove(at: index)
                case nil: nil
                }
            }
            cancelled?.continuation.resume(returning: .failure(.init(subject: "FrameRing", reason: .cancelled)))
        }
        let index = try outcome.get()
        switch state.withLock({ held in held.claimSlot(at: index, cancelled: Task.isCancelled) }) {
        case .acquired(var slot):
            slot.resetForReuse()
            return slot
        case .rejected(let failure, let offer):
            offer.resumeWaiter()
            throw failure
        }
    }

    func releaseUnusedSlot(_ slot: consuming FrameSlot) {
        precondition(slot.owner == ObjectIdentifier(commandQueue), "Frame slot belongs to another ring")
        let slotIndex = slot.index
        var slotToStore: FrameSlot? = slot
        let offer = state.withLock { held in
            held.slots[slotIndex] = slotToStore.take()
            return held.offerSlot(slotIndex)
        }
        offer.resumeWaiter()
    }

    public func recoverFromFault() async throws(DomainError<MetalPipelineReason>) {
        switch state.withLock({ $0.fault }) {
        case let fault?:
            try await DomainError<MetalPipelineReason>.catching(subject: "FrameRing", as: { (_: CancellationError) in .cancelled }, fault.drained.wait)
            try submissions.withLock { tracker throws(DomainError<MetalPipelineReason>) in
                try state.withLock { held throws(DomainError<MetalPipelineReason>) in
                    switch held.fault {
                    case let current? where current.drained === fault.drained:
                        tracker.discardHistory()
                        history.removeAll()
                        residency.flushPendingTransientReleases()
                        held.fault = nil
                    case let current?: throw .init(subject: "FrameRing", reason: .ringFaulted(current.firstSubmission))
                    case nil: break
                    }
                }
            }
        case nil: break
        }
    }

    // --- [SUBMISSION]

    public func submit(
        drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [],
        encode: (inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Void
    ) async throws(DomainError<MetalPipelineReason>) -> GPUSubmission {
        try await submit(drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, validate: {}, encode: encode)
    }

    func submit(
        drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, waitingFor: [QueueEventWait], signaling: [QueueEventSignal],
        validate: () throws(DomainError<MetalPipelineReason>) -> Void, encode: (inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Void
    ) async throws(DomainError<MetalPipelineReason>) -> GPUSubmission {
        let slot = try await acquireSlot()
        return try submit(
            slot, drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling,
            validate: { () throws(DomainError<MetalPipelineReason>) in
                try DomainError<MetalPipelineReason>.catching(subject: "FrameRing", as: { (_: any Error) in .cancelled }, Task.checkCancellation)
                try validate()
            }, encode: encode)
    }

    public func trySubmit(
        drawable: (() -> (any CAMetalDrawable)?)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [],
        encode: (inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Void
    ) throws(DomainError<MetalPipelineReason>) -> GPUSubmission? {
        switch try tryAcquireSlot() {
        case nil: return nil
        case let slot?:
            let target = drawable?()
            switch (drawable, target) {
            case (.some, nil):
                releaseUnusedSlot(slot)
                return nil
            default: return try submit(slot, drawable: target, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, encode: encode)
            }
        }
    }

    private func submit(
        _ slot: consuming FrameSlot, drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, waitingFor: [QueueEventWait], signaling: [QueueEventSignal] = [],
        validate: () throws(DomainError<MetalPipelineReason>) -> Void = {}, encode: (inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Void
    ) throws(DomainError<MetalPipelineReason>) -> GPUSubmission {
        precondition(slot.owner == ObjectIdentifier(commandQueue), "Frame slot belongs to another ring")
        var pending: FrameSlot? = slot
        return try submissions.withLock { tracker throws(DomainError<MetalPipelineReason>) in
            switch pending.take() {
            case let slot?:
                try submit(slot, drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, tracker: &tracker, validate: validate, encode: encode)
            case nil: preconditionFailure("Submission frame slot is absent")
            }
        }
    }

    private func submit(
        _ slot: consuming FrameSlot, drawable: (any CAMetalDrawable)?, presentation: DrawablePresentation, label: String?, waitingFor: [QueueEventWait], signaling: [QueueEventSignal],
        tracker: inout BarrierTracker, validate: () throws(DomainError<MetalPipelineReason>) -> Void, encode: (inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Void
    ) throws(DomainError<MetalPipelineReason>) -> GPUSubmission {
        let commandBuffer = slot.commandBuffer
        let allocator = slot.allocator
        let owner = slot.owner
        let slotIndex = slot.index
        commandBuffer.label = label
        commandBuffer.beginCommandBuffer(allocator: allocator)
        var workingTracker = tracker
        workingTracker.beginSubmission(completedThrough: completionEvent.signaledValue)
        var graph = PassGraph(
            commandQueue: commandQueue, commandBuffer: commandBuffer, scratch: slot.scratch, argumentTables: slot.argumentTables, fences: slot.fences, tracker: workingTracker, history: history)
        let recording = Result { () throws(DomainError<MetalPipelineReason>) in
            try validate()
            try encode(&graph)
        }
        commandBuffer.endCommandBuffer()
        let finished = graph.finish()
        let retentions = finished.retentions
        let measurements = finished.measurements
        var slotToStore: FrameSlot? = FrameSlot(
            index: slotIndex, owner: owner, allocator: allocator, commandBuffer: commandBuffer, scratch: finished.scratch, argumentTables: finished.argumentTables, fences: finished.fences)
        defer {
            switch slotToStore.take() {
            case let rejected?: releaseUnusedSlot(rejected)
            case nil: break
            }
        }
        try recording.get()
        try validate()
        let result = Deferred<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>>()
        let ticket: GPUCommitMetrics.ID = try state.withLock { held throws(DomainError<MetalPipelineReason>) in
            switch held.fault {
            case let fault?: throw .init(subject: "FrameRing", reason: .ringFaulted(fault.firstSubmission))
            case nil:
                switch slotToStore.take() {
                case .some(var slot):
                    residency.removePersistent(slot.scratch.trimUnusedSlabs(afterIdleFrames: 60))
                    residency.registerPersistent(slot.scratch.consumeUnregisteredBuffers())
                    residency.acquireTransient(retentions.allocations)
                    held.nextSubmissionID += 1
                    let ticket = held.nextSubmissionID
                    held.slots[slotIndex] = consume slot
                    held.inFlight.append(InFlightSubmission(id: ticket, slotIndex: slotIndex, retentions: retentions, measurements: measurements, result: result))
                    return ticket
                case nil: preconditionFailure("Submission frame slot is absent")
                }
            }
        }
        tracker = finished.tracker
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { [self] feedback in record(.metalFeedback(Feedback(start: feedback.gpuStartTime, end: feedback.gpuEndTime, error: feedback.error as NSError?)), for: ticket) }
        switch drawable {
        case let drawable?: commandQueue.waitForDrawable(drawable)
        case nil: break
        }
        waitingFor.forEach { wait in commandQueue.waitForEvent(wait.event, value: wait.value) }
        commandQueue.commit([commandBuffer], options: options)
        finished.submittedHistory.values.forEach { $0() }
        signaling.forEach { signal in commandQueue.signalEvent(signal.event, value: signal.value) }
        commandQueue.signalEvent(completionEvent, value: ticket.rawValue)
        switch drawable {
        case let drawable?:
            commandQueue.signalDrawable(drawable)
            switch presentation {
            case .immediate: drawable.present()
            case .afterMinimumDuration(let duration): drawable.present(afterMinimumDuration: duration)
            case .manual: break
            }
        case nil: break
        }
        completionEvent.notify(listener, atValue: ticket.rawValue) { [weak self] _, _ in self?.record(.signaled, for: ticket) }
        return GPUSubmission(id: ticket, owner: self, result: result)
    }

    public func awaitCompletion(_ submission: GPUSubmission) async throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics {
        switch ObjectIdentifier(submission.owner) {
        case ObjectIdentifier(self): try await submission.completion()
        default: throw .init(subject: "FrameRing", reason: .invalidPassUsage("Submission belongs to another ring"))
        }
    }

    // --- [COMPLETION]

    internal func recordFeedback(ticket: GPUCommitMetrics.ID, gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval, error: NSError?) {
        record(.reportedFeedback(Feedback(start: gpuStartTime, end: gpuEndTime, error: error)), for: ticket)
    }

    private struct CompletionResolution {
        let submission: InFlightSubmission
        let releasedSlot: SlotOffer
        let fault: GPUCommitMetrics.ID?
    }

    private func record(_ event: SubmissionEvent, for ticket: GPUCommitMetrics.ID) {
        let batch = state.withLock { held -> (rejected: (Deque<CapacityWaiter>, DomainError<MetalPipelineReason>)?, completed: [CompletionResolution], drained: Deferred<Void>?) in
            switch held.inFlight.firstIndex(where: { $0.id == ticket }) {
            case nil: return (nil, [], nil)
            case let index?:
                let rejection: (Deque<CapacityWaiter>, DomainError<MetalPipelineReason>)? =
                    switch held.inFlight[index].receive(event) {
                    case let error?: (held.fault(at: ticket), .init(subject: "FrameRing", reason: .submissionFailed(ticket, error)))
                    case nil: nil
                    }
                let fault = held.fault
                let readyCount = held.inFlight.prefix(while: \.progress.isComplete).count
                let completed = (0..<readyCount).map { _ in
                    let entry = held.inFlight.removeFirst()
                    residency.retireTransient(entry.retentions.allocations, inFlightCount: held.inFlight.count)
                    return CompletionResolution(submission: entry, releasedSlot: held.offerSlot(entry.slotIndex), fault: fault?.firstSubmission)
                }
                return (rejection, completed, held.inFlight.isEmpty ? fault?.drained : nil)
            }
        }
        switch batch.rejected {
        case let (waiters, failure)?: waiters.forEach { $0.continuation.resume(returning: .failure(failure)) }
        case nil: break
        }
        batch.completed.forEach { completion in
            let submission = completion.submission
            let outcome = submission.completion(faultedAt: completion.fault).map { feedback in
                GPUCommitMetrics(id: submission.id, gpuStartTime: feedback.start, gpuEndTime: feedback.end, passTimings: submission.measurements?.resolve() ?? [])
            }
            completion.releasedSlot.resumeWaiter()
            submission.result.resolve(outcome)
        }
        batch.drained?.resolve(())
    }
}
