internal import DequeModule
public import Errors
public import Foundation
@unsafe @preconcurrency public import Metal
public import QuartzCore
internal import Synchronization
public import Tagged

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

    public init(id: ID, gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval, error: NSError? = nil) {
        self.id = id
        self.gpuStartTime = gpuStartTime
        self.gpuEndTime = gpuEndTime
        self.error = error
    }
}

public struct FrameSlot: ~Copyable, Sendable {
    public let index: Int
    public let allocator: any MTL4CommandAllocator
    public let commandBuffer: any MTL4CommandBuffer
    public var scratch: ScratchArena
    public var argumentTables: ArgumentTablePool
    var fences: FencePool
    public var lastSignalValue: UInt64 = 0

    init(index: Int, allocator: sending any MTL4CommandAllocator, commandBuffer: sending any MTL4CommandBuffer, device: any MTLDevice) {
        self.index = index
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = ScratchArena(device: device)
        self.argumentTables = ArgumentTablePool(device: device)
        self.fences = FencePool(device: device)
    }

    init(
        index: Int, allocator: any MTL4CommandAllocator, commandBuffer: any MTL4CommandBuffer, scratch: consuming ScratchArena, argumentTables: consuming ArgumentTablePool,
        fences: consuming FencePool, lastSignalValue: UInt64 = 0
    ) {
        self.index = index
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
        self.lastSignalValue = lastSignalValue
    }

    fileprivate consuming func intoGraphComponents() -> SlotGraphComponents {
        SlotGraphComponents(index: index, allocator: allocator, commandBuffer: commandBuffer, scratch: scratch, argumentTables: argumentTables, fences: fences)
    }

    mutating func resetForReuse() {
        allocator.reset()
        scratch.reset()
        argumentTables.reset()
        fences.reset()
    }
}

private struct SlotGraphComponents: ~Copyable {
    let index: Int
    let allocator: any MTL4CommandAllocator
    let commandBuffer: any MTL4CommandBuffer
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var fences: FencePool
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class FrameRing: Sendable {
    // --- [CONSTANTS]

    private static let maxRetainedMetricHistory = 64

    // --- [STATE]

    private struct InFlightSubmission {
        let slotIndex: Int
        var feedbackArrived = false
        var eventArrived = false
        var gpuStartTime: CFTimeInterval = 0
        var gpuEndTime: CFTimeInterval = 0
        var feedbackError: NSError?
        var retentions: SubmissionRetentions
        var metricWaiters: [(id: UInt64, continuation: CheckedContinuation<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>, Never>)] = []
    }

    private struct RingState: ~Copyable {
        var slots: [3 of FrameSlot?] = [nil, nil, nil]
        var availableIndices: Deque<Int>
        var capacityWaiters: Deque<(id: UInt64, continuation: CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>)> = []
        var inFlight: [GPUCommitMetrics.ID: InFlightSubmission] = [:]
        var completedMetrics = BoundedCache<GPUCommitMetrics.ID, Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>>(capacity: maxRetainedMetricHistory)
        var nextSubmissionID: GPUCommitMetrics.ID = 0
        var faultedSubmission: GPUCommitMetrics.ID?

        mutating func offerSlot(_ index: Int) -> CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>? {
            guard faultedSubmission == nil, let waiter = capacityWaiters.popFirst() else {
                availableIndices.append(index)
                return nil
            }
            return waiter.continuation
        }
    }

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let completionEvent: any MTLSharedEvent
    public let residency: ResidencyLedger
    public let depth: RingDepth
    private let listener: MTLSharedEventListener
    private let nextWaiterID = Atomic<UInt64>(0)
    private let submissionLock = Mutex<Void>(())
    private let state: Mutex<RingState>

    public init(device: any MTLDevice, depth: RingDepth = .triple, label: String = "MetalPipeline.FrameRing") throws(DomainError<MetalPipelineReason>) {
        guard device.supportsFamily(.metal4) else { throw .init(subject: label, reason: .metal4Unsupported) }
        guard let commandQueue = device.makeMTL4CommandQueue() else { throw .init(subject: label, reason: .resourceCreationFailed("MTL4CommandQueue")) }
        guard let completionEvent = device.makeSharedEvent() else { throw .init(subject: label, reason: .resourceCreationFailed("MTLSharedEvent")) }
        let residency = try ResidencyLedger(device: device, queue: commandQueue)
        let queue = DispatchQueue(label: "\(label).completion", qos: .userInteractive)
        var initialSlots: [3 of FrameSlot?] = [nil, nil, nil]
        for index in 0..<depth.rawValue {
            guard let allocator = device.makeCommandAllocator() else { throw .init(subject: label, reason: .resourceCreationFailed("MTL4CommandAllocator[\(index)]")) }
            guard let commandBuffer = device.makeCommandBuffer() else { throw .init(subject: label, reason: .resourceCreationFailed("MTL4CommandBuffer[\(index)]")) }
            initialSlots[index] = FrameSlot(index: index, allocator: allocator, commandBuffer: commandBuffer, device: device)
        }
        self.device = device
        self.commandQueue = commandQueue
        self.completionEvent = completionEvent
        self.residency = residency
        self.depth = depth
        self.listener = MTLSharedEventListener(dispatchQueue: queue)
        var ringState = RingState(slots: initialSlots, availableIndices: Deque(0..<depth.rawValue))
        ringState.inFlight.reserveCapacity(depth.rawValue)
        self.state = Mutex(ringState)
    }

    // --- [ACQUISITION]

    public var inFlightCount: Int { state.withLock { held in held.inFlight.count } }

    public var faultedSubmissionID: GPUCommitMetrics.ID? { state.withLock { held in held.faultedSubmission } }

    public func tryAcquireSlot() throws(DomainError<MetalPipelineReason>) -> FrameSlot? {
        var slot: FrameSlot? = try state.withLock { held throws(DomainError<MetalPipelineReason>) in
            if let faulted = held.faultedSubmission { throw .init(subject: "FrameRing", reason: .ringFaulted(faulted)) }
            guard let slotIndex = held.availableIndices.popFirst() else { return nil }
            return held.slots[slotIndex].take()
        }
        slot?.resetForReuse()
        return slot
    }

    public func acquireSlot() async throws(DomainError<MetalPipelineReason>) -> FrameSlot {
        guard !Task.isCancelled else { throw .init(subject: "FrameRing", reason: .cancelled) }
        if let slot = try tryAcquireSlot() { return slot }
        let waiterID = nextWaiterID.add(1, ordering: .relaxed).newValue
        let outcome: Result<Int, DomainError<MetalPipelineReason>> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Result<Int, DomainError<MetalPipelineReason>>? = state.withLock { held in
                    if let faulted = held.faultedSubmission { return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .ringFaulted(faulted))) }
                    if Task.isCancelled { return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .cancelled)) }
                    if let index = held.availableIndices.popFirst() { return .success(index) }
                    held.capacityWaiters.append((id: waiterID, continuation: continuation))
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let cancelledWaiter = state.withLock { held -> CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>? in
                guard let index = held.capacityWaiters.firstIndex(where: { waiter in waiter.id == waiterID }) else { return nil }
                return held.capacityWaiters.remove(at: index).continuation
            }
            cancelledWaiter?.resume(returning: .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .cancelled)))
        }
        let index = try outcome.get()
        var nextWaiter: CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>?
        let acquired: Result<FrameSlot, DomainError<MetalPipelineReason>> = state.withLock { held in
            let reason: MetalPipelineReason? = Task.isCancelled ? .cancelled : held.faultedSubmission.map(MetalPipelineReason.ringFaulted)
            if let reason {
                nextWaiter = held.offerSlot(index)
                return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: reason))
            }
            guard let slot = held.slots[index].take() else { preconditionFailure("Reserved frame slot is absent") }
            return .success(slot)
        }
        nextWaiter?.resume(returning: .success(index))
        var slot = try acquired.get()
        slot.resetForReuse()
        return slot
    }

    public func releaseUnusedSlot(_ slot: consuming FrameSlot) {
        let slotIndex = slot.index
        var slotToStore: FrameSlot? = slot
        let waiter = state.withLock { held in
            held.slots[slotIndex] = slotToStore.take()
            return held.offerSlot(slotIndex)
        }
        waiter?.resume(returning: .success(slotIndex))
    }

    public func recoverFromFault() async throws(DomainError<MetalPipelineReason>) {
        let pendingIDs: [GPUCommitMetrics.ID] = state.withLock { held in held.inFlight.keys.sorted() }
        for submissionID in pendingIDs {
            do { _ = try await awaitCompletion(submissionID) } catch {
                guard case .cancelled = error.reason else { continue }
                break
            }
        }
        try state.withLock { held throws(DomainError<MetalPipelineReason>) in
            if let ticket = held.inFlight.keys.min() { throw .init(subject: "FrameRing", reason: .ringFaulted(held.faultedSubmission ?? ticket)) }
            residency.flushPendingTransientReleases()
            held.faultedSubmission = nil
        }
    }

    // --- [SUBMISSION]

    public func submit(
        _ slot: consuming FrameSlot, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, waitingFor: [QueueEventWait] = [],
        signaling: [QueueEventSignal] = [], encode: (inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Void
    ) throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics.ID {
        let components = slot.intoGraphComponents()
        let commandBuffer = components.commandBuffer
        if let label { commandBuffer.label = label }
        commandBuffer.beginCommandBuffer(allocator: components.allocator)
        var graph = PassGraph(commandQueue: commandQueue, commandBuffer: commandBuffer, scratch: components.scratch, argumentTables: components.argumentTables, fences: components.fences)
        do { try encode(&graph) } catch {
            commandBuffer.endCommandBuffer()
            let finished = graph.finish()
            releaseUnusedSlot(
                FrameSlot(
                    index: components.index, allocator: components.allocator, commandBuffer: commandBuffer, scratch: finished.scratch, argumentTables: finished.argumentTables, fences: finished.fences)
            )
            throw error
        }
        commandBuffer.endCommandBuffer()
        let finished = graph.finish()

        let retentions = finished.retentions
        let slotIndex = components.index
        var slotToStore: FrameSlot? = FrameSlot(
            index: slotIndex, allocator: components.allocator, commandBuffer: commandBuffer, scratch: finished.scratch, argumentTables: finished.argumentTables, fences: finished.fences)
        do {
            return try submissionLock.withLock { _ throws(DomainError<MetalPipelineReason>) in
                let ticket: GPUCommitMetrics.ID = try state.withLock { held throws(DomainError<MetalPipelineReason>) in
                    if let faulted = held.faultedSubmission { throw .init(subject: "FrameRing", reason: .ringFaulted(faulted)) }
                    guard var admittedSlot = slotToStore.take() else { preconditionFailure("Submission frame slot is absent") }
                    residency.removePersistent(admittedSlot.scratch.trimUnusedSlabs(afterIdleFrames: 60))
                    residency.registerPersistent(admittedSlot.scratch.consumeUnregisteredBuffers())
                    residency.registerICBPipelines(compute: retentions.computePipelines, render: retentions.renderPipelines)
                    residency.acquireTransient(retentions.allocations)
                    held.nextSubmissionID += 1
                    let nextTicket = held.nextSubmissionID
                    admittedSlot.lastSignalValue = nextTicket.rawValue
                    held.slots[slotIndex] = consume admittedSlot
                    held.inFlight[nextTicket] = InFlightSubmission(slotIndex: slotIndex, retentions: retentions)
                    return nextTicket
                }

                let options = MTL4CommitOptions()
                options.addFeedbackHandler { [self] feedback in recordFeedback(ticket: ticket, gpuStartTime: feedback.gpuStartTime, gpuEndTime: feedback.gpuEndTime, error: feedback.error as NSError?)
                }

                if let drawable { commandQueue.waitForDrawable(drawable) }
                for wait in waitingFor { commandQueue.waitForEvent(wait.event, value: wait.value) }
                commandQueue.commit([commandBuffer], options: options)
                for signal in signaling { commandQueue.signalEvent(signal.event, value: signal.value) }
                commandQueue.signalEvent(completionEvent, value: ticket.rawValue)
                if let drawable {
                    commandQueue.signalDrawable(drawable)
                    switch presentation {
                    case .immediate: drawable.present()
                    case .afterMinimumDuration(let duration): drawable.present(afterMinimumDuration: duration)
                    case .manual: ()
                    }
                }
                completionEvent.notify(listener, atValue: ticket.rawValue) { [weak self] _, _ in self?.recordEventSignal(ticket: ticket) }
                return ticket
            }
        } catch {
            if let rejected = slotToStore.take() { releaseUnusedSlot(rejected) }
            throw error
        }
    }

    public func awaitCompletion(_ submissionID: GPUCommitMetrics.ID) async throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics {
        let waiterID = nextWaiterID.add(1, ordering: .relaxed).newValue
        let outcome: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>? = state.withLock { held in
                    guard submissionID > 0, submissionID <= held.nextSubmissionID else {
                        return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .invalidPassUsage("Unknown submission \(submissionID)")))
                    }
                    if let cached = held.completedMetrics[submissionID] { return cached }
                    if held.inFlight[submissionID] != nil {
                        if Task.isCancelled { return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .cancelled)) }
                        held.inFlight[submissionID]?.metricWaiters.append((id: waiterID, continuation: continuation))
                        return nil
                    }
                    if let faulted = held.faultedSubmission, faulted == submissionID { return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .ringFaulted(faulted))) }
                    return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .invalidPassUsage("Expired submission metrics \(submissionID)")))
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let cancelledWaiter = state.withLock { held -> CheckedContinuation<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>, Never>? in
                guard let index = held.inFlight[submissionID]?.metricWaiters.firstIndex(where: { entry in entry.id == waiterID }) else { return nil }
                return held.inFlight[submissionID]?.metricWaiters.remove(at: index).continuation
            }
            cancelledWaiter?.resume(returning: .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .cancelled)))
        }
        return try outcome.get()
    }

    // --- [COMPLETION]

    internal func recordFeedback(ticket: GPUCommitMetrics.ID, gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval, error: NSError?) {
        var failedWaiters: Deque<(id: UInt64, continuation: CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>)> = []
        let (completion, faultCompletions) = state.withLock { held -> (CompletionResolution?, [CompletionResolution]) in
            guard var entry = held.inFlight[ticket] else { return (nil, []) }
            entry.feedbackArrived = true
            entry.gpuStartTime = gpuStartTime
            entry.gpuEndTime = gpuEndTime
            entry.feedbackError = entry.feedbackError ?? error
            if error != nil, held.faultedSubmission == nil {
                held.faultedSubmission = ticket
                failedWaiters = exchange(&held.capacityWaiters, with: [])
            }
            held.inFlight[ticket] = entry
            if held.faultedSubmission != nil {
                let tickets = held.inFlight.keys.sorted()
                return (nil, tickets.compactMap { completedTicket in tryResolve(ticket: completedTicket, in: &held) })
            }
            return (tryResolve(ticket: ticket, in: &held), [])
        }
        if let error {
            let failure = DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .submissionFailed(ticket, error))
            for waiter in failedWaiters { waiter.continuation.resume(returning: .failure(failure)) }
        }
        if let completion { finishResolution(completion) }
        for completion in faultCompletions { finishResolution(completion) }
    }

    internal func recordEventSignal(ticket: GPUCommitMetrics.ID) {
        let completion = state.withLock { held -> CompletionResolution? in
            guard var entry = held.inFlight[ticket] else { return nil }
            entry.eventArrived = true
            held.inFlight[ticket] = entry
            return tryResolve(ticket: ticket, in: &held)
        }
        if let completion { finishResolution(completion) }
    }

    private struct CompletionResolution {
        let outcome: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>
        let metricWaiters: [(id: UInt64, continuation: CheckedContinuation<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>, Never>)]
        let grantedSlot: (index: Int, continuation: CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>)?
    }

    private func tryResolve(ticket: GPUCommitMetrics.ID, in held: inout RingState) -> CompletionResolution? {
        guard let entry = held.inFlight[ticket], entry.feedbackArrived, entry.eventArrived || held.faultedSubmission != nil else { return nil }
        held.inFlight.removeValue(forKey: ticket)
        let metrics = GPUCommitMetrics(id: ticket, gpuStartTime: entry.gpuStartTime, gpuEndTime: entry.gpuEndTime, error: entry.feedbackError)
        let pipelineError: DomainError<MetalPipelineReason>? =
            entry.feedbackError.map { nsError in DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .submissionFailed(ticket, nsError)) }
            ?? held.faultedSubmission.map { faulted in DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .ringFaulted(faulted)) }
        let outcome: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>> = pipelineError.map(Result.failure) ?? .success(metrics)
        held.completedMetrics[ticket] = outcome

        residency.retireTransient(entry.retentions.allocations, inFlightCount: held.inFlight.count)
        let grantedSlot = held.offerSlot(entry.slotIndex).map { (index: entry.slotIndex, continuation: $0) }
        return CompletionResolution(outcome: outcome, metricWaiters: entry.metricWaiters, grantedSlot: grantedSlot)
    }

    private func finishResolution(_ resolution: CompletionResolution) {
        if let grant = resolution.grantedSlot { grant.continuation.resume(returning: .success(grant.index)) }
        for waiter in resolution.metricWaiters { waiter.continuation.resume(returning: resolution.outcome) }
    }
}
