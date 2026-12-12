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

    fileprivate init(index: Int, owner: ObjectIdentifier, allocator: sending any MTL4CommandAllocator, commandBuffer: sending any MTL4CommandBuffer, device: any MTLDevice) {
        self.index = index
        self.owner = owner
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = ScratchArena(device: device)
        self.argumentTables = ArgumentTablePool(device: device)
        self.fences = FencePool(device: device)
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

    private struct InFlightSubmission {
        let id: GPUCommitMetrics.ID
        let slotIndex: Int
        var feedback: Feedback?
        var eventArrived = false
        let retentions: SubmissionRetentions
        let measurements: PassMeasurements?
        let result: Deferred<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>>

        var completedFeedback: Feedback? { feedback.flatMap { eventArrived || $0.error != nil ? $0 : nil } }
    }

    private struct CapacityWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>
    }

    private struct RingState: ~Copyable {
        var slots: [3 of FrameSlot?] = [nil, nil, nil]
        var availableIndices: Deque<Int>
        var capacityWaiters: Deque<CapacityWaiter> = []
        var inFlight: Deque<InFlightSubmission> = []
        var nextSubmissionID: GPUCommitMetrics.ID = 0
        var faultedSubmission: GPUCommitMetrics.ID?

        mutating func offerSlot(_ index: Int) -> CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>? {
            let waiter = faultedSubmission == nil ? capacityWaiters.popFirst() : nil
            switch waiter {
            case let waiter?: return waiter.continuation
            case nil:
                availableIndices.append(index)
                return nil
            }
        }
    }

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    private let completionEvent: any MTLSharedEvent
    public let residency: ResidencyLedger
    public let depth: RingDepth
    let history = FrameHistory()
    private let listener: MTLSharedEventListener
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
        let queue = DispatchQueue(label: "\(label).completion", qos: .userInteractive)
        var initialSlots: [3 of FrameSlot?] = [nil, nil, nil]
        for index in 0..<depth.rawValue {
            guard let allocator = device.makeCommandAllocator() else { throw .init(subject: label, reason: .resourceCreationFailed("MTL4CommandAllocator[\(index)]")) }
            guard let commandBuffer = device.makeCommandBuffer() else { throw .init(subject: label, reason: .resourceCreationFailed("MTL4CommandBuffer[\(index)]")) }
            initialSlots[index] = FrameSlot(index: index, owner: ObjectIdentifier(commandQueue), allocator: allocator, commandBuffer: commandBuffer, device: device)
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

    func tryAcquireSlot() throws(DomainError<MetalPipelineReason>) -> FrameSlot? {
        var slot: FrameSlot? = try state.withLock { held throws(DomainError<MetalPipelineReason>) in
            if let faulted = held.faultedSubmission { throw .init(subject: "FrameRing", reason: .ringFaulted(faulted)) }
            guard let slotIndex = held.availableIndices.popFirst() else { return nil }
            return held.slots[slotIndex].take()
        }
        slot?.resetForReuse()
        return slot
    }

    func acquireSlot() async throws(DomainError<MetalPipelineReason>) -> FrameSlot {
        guard !Task.isCancelled else { throw .init(subject: "FrameRing", reason: .cancelled) }
        if let slot = try tryAcquireSlot() { return slot }
        let waiterID = nextWaiterID.add(1, ordering: .relaxed).newValue
        let outcome: Result<Int, DomainError<MetalPipelineReason>> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Result<Int, DomainError<MetalPipelineReason>>? = state.withLock { held in
                    if let faulted = held.faultedSubmission { return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .ringFaulted(faulted))) }
                    if Task.isCancelled { return .failure(DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .cancelled)) }
                    if let index = held.availableIndices.popFirst() { return .success(index) }
                    held.capacityWaiters.append(CapacityWaiter(id: waiterID, continuation: continuation))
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

    func releaseUnusedSlot(_ slot: consuming FrameSlot) {
        precondition(slot.owner == ObjectIdentifier(commandQueue), "Frame slot belongs to another ring")
        let slotIndex = slot.index
        var slotToStore: FrameSlot? = slot
        let waiter = state.withLock { held in
            held.slots[slotIndex] = slotToStore.take()
            return held.offerSlot(slotIndex)
        }
        waiter?.resume(returning: .success(slotIndex))
    }

    public func recoverFromFault() async throws(DomainError<MetalPipelineReason>) {
        let recovery = state.withLock { held in held.faultedSubmission.map { ($0, held.inFlight.map(\.result)) } }
        switch recovery {
        case let (fault, pending)?:
            for completion in pending { do throws(CancellationError) { _ = try await completion.wait() } catch { throw .init(subject: "FrameRing", reason: .cancelled) } }
            try submissions.withLock { tracker throws(DomainError<MetalPipelineReason>) in
                try state.withLock { held throws(DomainError<MetalPipelineReason>) in
                    switch (held.faultedSubmission, held.inFlight.isEmpty) {
                    case (let current?, true) where current <= fault:
                        tracker.discardHistory()
                        history.removeAll()
                        residency.flushPendingTransientReleases()
                        held.faultedSubmission = nil
                    case (let current?, _): throw .init(subject: "FrameRing", reason: .ringFaulted(current))
                    case (nil, _): ()
                    }
                }
            }
        case nil: ()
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
                if Task.isCancelled { throw .init(subject: "FrameRing", reason: .cancelled) }
                try validate()
            }, encode: encode)
    }

    public func trySubmit(
        drawable: (() -> (any CAMetalDrawable)?)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [],
        encode: (inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Void
    ) throws(DomainError<MetalPipelineReason>) -> GPUSubmission? {
        guard let slot = try tryAcquireSlot() else { return nil }
        let target = drawable?()
        switch (drawable, target) {
        case (.some, nil):
            releaseUnusedSlot(slot)
            return nil
        default: return try submit(slot, drawable: target, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, encode: encode)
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
        do throws(DomainError<MetalPipelineReason>) {
            try recording.get()
            try validate()
            let result = Deferred<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>>()
            let ticket: GPUCommitMetrics.ID = try state.withLock { held throws(DomainError<MetalPipelineReason>) in
                let _: Void =
                    switch held.faultedSubmission {
                    case let faulted?: throw .init(subject: "FrameRing", reason: .ringFaulted(faulted))
                    case nil: ()
                    }
                switch slotToStore.take() {
                case .some(var slot):
                    residency.removePersistent(slot.scratch.trimUnusedSlabs(afterIdleFrames: 60))
                    residency.registerPersistent(slot.scratch.consumeUnregisteredBuffers())
                    residency.registerICBPipelines(compute: retentions.computePipelines, render: retentions.renderPipelines)
                    residency.acquireTransient(retentions.allocations)
                    held.nextSubmissionID += 1
                    let ticket = held.nextSubmissionID
                    held.slots[slotIndex] = consume slot
                    held.inFlight.append(InFlightSubmission(id: ticket, slotIndex: slotIndex, retentions: retentions, measurements: measurements, result: result))
                    return ticket
                case nil: preconditionFailure("Submission frame slot is absent")
                }
            }
            tracker = finished.tracker
            let options = MTL4CommitOptions()
            options.addFeedbackHandler { [self] feedback in recordFeedback(ticket: ticket, gpuStartTime: feedback.gpuStartTime, gpuEndTime: feedback.gpuEndTime, error: feedback.error as NSError?) }
            if let drawable { commandQueue.waitForDrawable(drawable) }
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
                case .manual: ()
                }
            case nil: ()
            }
            completionEvent.notify(listener, atValue: ticket.rawValue) { [weak self] _, _ in self?.recordEventSignal(ticket: ticket) }
            return GPUSubmission(id: ticket, owner: self, result: result)
        } catch {
            switch slotToStore.take() {
            case let rejected?: releaseUnusedSlot(rejected)
            case nil: ()
            }
            throw error
        }
    }

    public func awaitCompletion(_ submission: GPUSubmission) async throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics {
        switch submission.owner === self {
        case true: try await submission.completion()
        case false: throw .init(subject: "FrameRing", reason: .invalidPassUsage("Submission belongs to another ring"))
        }
    }

    // --- [COMPLETION]

    internal func recordFeedback(ticket: GPUCommitMetrics.ID, gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval, error: NSError?) {
        let (completed, rejected) = state.withLock { held -> ([CompletionResolution], Deque<CapacityWaiter>) in
            guard let index = held.inFlight.firstIndex(where: { $0.id == ticket }), held.inFlight[index].feedback == nil else { return ([], []) }
            held.inFlight[index].feedback = Feedback(start: gpuStartTime, end: gpuEndTime, error: error)
            switch error {
            case .some:
                let faulted = held.faultedSubmission
                held.faultedSubmission = faulted.map { min($0, ticket) } ?? ticket
                let waiters = faulted == nil ? exchange(&held.capacityWaiters, with: []) : []
                return (resolveReady(in: &held), waiters)
            case nil: return (resolveReady(in: &held), [])
            }
        }
        if let error, !rejected.isEmpty {
            let failure = DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .submissionFailed(ticket, error))
            rejected.forEach { waiter in waiter.continuation.resume(returning: .failure(failure)) }
        }
        completed.forEach(finishResolution)
    }

    internal func recordEventSignal(ticket: GPUCommitMetrics.ID) {
        let completed = state.withLock { held -> [CompletionResolution] in
            guard let index = held.inFlight.firstIndex(where: { $0.id == ticket }) else { return [] }
            held.inFlight[index].eventArrived = true
            return resolveReady(in: &held)
        }
        completed.forEach(finishResolution)
    }

    private struct CompletionResolution {
        let outcome: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>
        let result: Deferred<Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>>
        let grantedSlot: (index: Int, continuation: CheckedContinuation<Result<Int, DomainError<MetalPipelineReason>>, Never>)?
    }

    private func resolveReady(in held: inout RingState) -> [CompletionResolution] {
        var completed: [CompletionResolution] = []
        while let feedback = held.inFlight.first?.completedFeedback {
            let entry = held.inFlight.removeFirst()
            let error = feedback.error.map { MetalPipelineReason.submissionFailed(entry.id, $0) } ?? held.faultedSubmission.flatMap { faulted in entry.id > faulted ? .ringFaulted(faulted) : nil }
            let outcome: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>> =
                switch error {
                case let error?: .failure(.init(subject: "FrameRing", reason: error))
                case nil: .success(GPUCommitMetrics(id: entry.id, gpuStartTime: feedback.start, gpuEndTime: feedback.end, passTimings: entry.measurements?.resolve() ?? []))
                }
            residency.retireTransient(entry.retentions.allocations, inFlightCount: held.inFlight.count)
            let grantedSlot = held.offerSlot(entry.slotIndex).map { (index: entry.slotIndex, continuation: $0) }
            completed.append(CompletionResolution(outcome: outcome, result: entry.result, grantedSlot: grantedSlot))
        }
        return completed
    }

    private func finishResolution(_ resolution: CompletionResolution) {
        if let slot = resolution.grantedSlot { slot.continuation.resume(returning: .success(slot.index)) }
        resolution.result.resolve(resolution.outcome)
    }
}
