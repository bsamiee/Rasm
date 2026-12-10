public import Foundation
@unsafe @preconcurrency public import Metal
public import QuartzCore
internal import Synchronization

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

public struct FrameSubmissionID: Hashable, Comparable, Sendable {
    public let rawValue: UInt64

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct GPUCommitMetrics: Sendable {
    public let submissionID: FrameSubmissionID
    public let gpuStartTime: CFTimeInterval
    public let gpuEndTime: CFTimeInterval
    public let error: NSError?

    public init(submissionID: FrameSubmissionID, gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval, error: NSError? = nil) {
        self.submissionID = submissionID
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
    public var lastSignalValue: UInt64 = 0

    init(
        index: Int,
        allocator: sending any MTL4CommandAllocator,
        commandBuffer: sending any MTL4CommandBuffer,
        device: any MTLDevice,
    ) {
        self.index = index
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = ScratchArena(device: device)
        self.argumentTables = ArgumentTablePool(device: device)
    }

    init(
        index: Int,
        allocator: any MTL4CommandAllocator,
        commandBuffer: any MTL4CommandBuffer,
        scratch: consuming ScratchArena,
        argumentTables: consuming ArgumentTablePool,
        lastSignalValue: UInt64 = 0,
    ) {
        self.index = index
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.lastSignalValue = lastSignalValue
    }

    fileprivate consuming func intoGraphComponents() -> SlotGraphComponents {
        SlotGraphComponents(
            index: index,
            allocator: allocator,
            commandBuffer: commandBuffer,
            scratch: scratch,
            argumentTables: argumentTables,
        )
    }

    mutating func resetForReuse() {
        allocator.reset()
        scratch.reset()
        argumentTables.reset()
    }
}

private struct SlotGraphComponents: ~Copyable {
    let index: Int
    let allocator: any MTL4CommandAllocator
    let commandBuffer: any MTL4CommandBuffer
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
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
        var metricWaiters: [(id: UUID, continuation: CheckedContinuation<Result<GPUCommitMetrics, MetalPipelineError>, Never>)] = []
    }

    private struct RingState: ~Copyable {
        var slots: [3 of FrameSlot?] = [nil, nil, nil]
        var availableIndices: [Int]
        var capacityWaiters: [(id: UUID, continuation: CheckedContinuation<Result<Void, MetalPipelineError>, Never>)] = []
        var inFlight: [UInt64: InFlightSubmission] = [:]
        var completedMetrics: [UInt64: Result<GPUCommitMetrics, MetalPipelineError>] = [:]
        var nextSubmissionID: UInt64 = 0
        var faultedSubmission: FrameSubmissionID?
    }

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let completionEvent: any MTLSharedEvent
    public let residency: ResidencyLedger
    public let depth: RingDepth
    private let listener: Mutex<MTLSharedEventListener>
    private let state: Mutex<RingState>

    public init(
        device: any MTLDevice,
        depth: RingDepth = .triple,
        label: String = "MetalPipeline.FrameRing",
    ) throws(MetalPipelineError) {
        guard device.supportsFamily(.metal4) else {
            throw MetalPipelineError(subject: label, reason: .metal4Unsupported)
        }
        guard let commandQueue = device.makeMTL4CommandQueue() else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTL4CommandQueue"))
        }
        guard let completionEvent = device.makeSharedEvent() else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTLSharedEvent"))
        }
        let residency = try ResidencyLedger(device: device, queue: commandQueue)
        let queue = DispatchQueue(label: "\(label).completion", qos: .userInteractive)
        var initialSlots: [3 of FrameSlot?] = [nil, nil, nil]
        for index in 0..<depth.rawValue {
            guard let allocator = device.makeCommandAllocator() else {
                throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTL4CommandAllocator[\(index)]"))
            }
            guard let commandBuffer = device.makeCommandBuffer() else {
                throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTL4CommandBuffer[\(index)]"))
            }
            initialSlots[index] = FrameSlot(index: index, allocator: allocator, commandBuffer: commandBuffer, device: device)
        }
        self.device = device
        self.commandQueue = commandQueue
        self.completionEvent = completionEvent
        self.residency = residency
        self.depth = depth
        self.listener = Mutex(MTLSharedEventListener(dispatchQueue: queue))
        self.state = Mutex(RingState(slots: initialSlots, availableIndices: Array(0..<depth.rawValue)))
    }

    // --- [ACQUISITION]

    public var inFlightCount: Int {
        state.withLock { held in held.inFlight.count }
    }

    public var faultedSubmissionID: FrameSubmissionID? {
        state.withLock { held in held.faultedSubmission }
    }

    public func tryAcquireSlot() throws(MetalPipelineError) -> FrameSlot? {
        var slot: FrameSlot? = try state.withLock { held throws(MetalPipelineError) in
            if let faulted = held.faultedSubmission {
                throw MetalPipelineError(subject: "FrameRing", reason: .ringFaulted(faulted.rawValue))
            }
            guard !held.availableIndices.isEmpty else { return nil }
            let slotIndex = held.availableIndices.removeFirst()
            return held.slots[slotIndex].take()
        }
        slot?.resetForReuse()
        return slot
    }

    public func acquireSlot() async throws(MetalPipelineError) -> FrameSlot {
        while true {
            if let slot = try tryAcquireSlot() {
                return slot
            }
            guard !Task.isCancelled else {
                throw MetalPipelineError(subject: "FrameRing", reason: .cancelled)
            }
            let waiterID = UUID()
            let outcome: Result<Void, MetalPipelineError> = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Result<Void, MetalPipelineError>? = state.withLock { held in
                        if let faulted = held.faultedSubmission {
                            return .failure(MetalPipelineError(subject: "FrameRing", reason: .ringFaulted(faulted.rawValue)))
                        }
                        if Task.isCancelled {
                            return .failure(MetalPipelineError(subject: "FrameRing", reason: .cancelled))
                        }
                        if !held.availableIndices.isEmpty {
                            return .success(())
                        }
                        held.capacityWaiters.append((id: waiterID, continuation: continuation))
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                let cancelledWaiter = state.withLock { held -> CheckedContinuation<Result<Void, MetalPipelineError>, Never>? in
                    guard let index = held.capacityWaiters.firstIndex(where: { entry in entry.id == waiterID }) else { return nil }
                    return held.capacityWaiters.remove(at: index).continuation
                }
                cancelledWaiter?.resume(returning: .failure(MetalPipelineError(subject: "FrameRing", reason: .cancelled)))
            }
            try outcome.get()
        }
    }

    public func releaseUnusedSlot(_ slot: consuming FrameSlot) {
        let slotIndex = slot.index
        var slotToStore: FrameSlot? = slot
        slotToStore?.resetForReuse()
        let waiter: (id: UUID, continuation: CheckedContinuation<Result<Void, MetalPipelineError>, Never>)? = state.withLock { held in
            held.slots[slotIndex] = slotToStore.take()
            if held.faultedSubmission == nil {
                held.availableIndices.append(slotIndex)
            }
            return held.capacityWaiters.isEmpty ? nil : held.capacityWaiters.removeFirst()
        }
        waiter?.continuation.resume(returning: .success(()))
    }

    public func recoverFromFault() async throws(MetalPipelineError) {
        let pendingIDs: [FrameSubmissionID] = state.withLock { held in
            held.inFlight.keys.sorted().map(FrameSubmissionID.init)
        }
        for submissionID in pendingIDs {
            _ = await Result { () async throws(MetalPipelineError) in try await awaitCompletion(submissionID) }
        }
        let waiters: [(id: UUID, continuation: CheckedContinuation<Result<Void, MetalPipelineError>, Never>)] = state.withLock { held in
            guard held.inFlight.isEmpty else { return [] }
            for index in 0..<depth.rawValue {
                held.slots[index]?.resetForReuse()
            }
            held.faultedSubmission = nil
            held.availableIndices = Array(0..<depth.rawValue)
            let waiting = held.capacityWaiters
            held.capacityWaiters.removeAll(keepingCapacity: true)
            return waiting
        }
        residency.flushPendingTransientReleases()
        for waiter in waiters {
            waiter.continuation.resume(returning: .success(()))
        }
    }

    // --- [SUBMISSION]

    public func submit(
        _ slot: consuming FrameSlot,
        drawable: (any CAMetalDrawable)? = nil,
        presentation: DrawablePresentation = .immediate,
        label: String? = nil,
        encode: (inout PassGraph) throws(MetalPipelineError) -> Void,
    ) throws(MetalPipelineError) -> FrameSubmissionID {
        let components = slot.intoGraphComponents()
        let commandBuffer = components.commandBuffer
        if let label {
            commandBuffer.label = label
        }
        commandBuffer.beginCommandBuffer(allocator: components.allocator)
        var graph = PassGraph(
            commandQueue: commandQueue,
            commandBuffer: commandBuffer,
            scratch: components.scratch,
            argumentTables: components.argumentTables,
        )
        let encodeOutcome = Result { () throws(MetalPipelineError) in try encode(&graph) }
        commandBuffer.endCommandBuffer()

        let finished = graph.finish()
        if case .failure(let error) = encodeOutcome {
            releaseUnusedSlot(
                FrameSlot(
                    index: components.index,
                    allocator: components.allocator,
                    commandBuffer: commandBuffer,
                    scratch: finished.scratch,
                    argumentTables: finished.argumentTables,
                )
            )
            throw error
        }

        let retentions = finished.retentions
        let scratchBuffers: [any MTLAllocation] = finished.scratch.buffers
        residency.registerPersistent(scratchBuffers)
        residency.acquireTransient(retentions.allocations)

        let slotIndex = components.index
        var slotToStore: FrameSlot? = FrameSlot(
            index: slotIndex,
            allocator: components.allocator,
            commandBuffer: commandBuffer,
            scratch: finished.scratch,
            argumentTables: finished.argumentTables,
        )
        let ticket: UInt64 = state.withLock { held in
            held.nextSubmissionID += 1
            let nextTicket = held.nextSubmissionID
            slotToStore?.lastSignalValue = nextTicket
            held.slots[slotIndex] = slotToStore.take()
            held.inFlight[nextTicket] = InFlightSubmission(slotIndex: slotIndex, retentions: retentions)
            return nextTicket
        }

        let options = MTL4CommitOptions()
        options.addFeedbackHandler { [weak self] feedback in
            self?.recordFeedback(
                ticket: ticket,
                gpuStartTime: feedback.gpuStartTime,
                gpuEndTime: feedback.gpuEndTime,
                error: feedback.error as NSError?,
            )
        }

        commit(commandBuffer, options: options, drawable: drawable, presentation: presentation)
        commandQueue.signalEvent(completionEvent, value: ticket)

        listener.withLock { activeListener in
            completionEvent.notify(activeListener, atValue: ticket) { [weak self] _, _ in
                self?.recordEventSignal(ticket: ticket)
            }
        }
        return FrameSubmissionID(ticket)
    }

    public func awaitCompletion(_ submissionID: FrameSubmissionID) async throws(MetalPipelineError) -> GPUCommitMetrics {
        let waiterID = UUID()
        let outcome: Result<GPUCommitMetrics, MetalPipelineError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Result<GPUCommitMetrics, MetalPipelineError>? = state.withLock { held in
                    if let cached = held.completedMetrics[submissionID.rawValue] {
                        return cached
                    }
                    if var pending = held.inFlight[submissionID.rawValue] {
                        if Task.isCancelled {
                            return .failure(MetalPipelineError(subject: "FrameRing", reason: .cancelled))
                        }
                        pending.metricWaiters.append((id: waiterID, continuation: continuation))
                        held.inFlight[submissionID.rawValue] = pending
                        return nil
                    }
                    if let faulted = held.faultedSubmission, faulted == submissionID {
                        return .failure(MetalPipelineError(subject: "FrameRing", reason: .ringFaulted(faulted.rawValue)))
                    }
                    return .success(GPUCommitMetrics(submissionID: submissionID, gpuStartTime: 0, gpuEndTime: 0))
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            let cancelledWaiter = state.withLock { held -> CheckedContinuation<Result<GPUCommitMetrics, MetalPipelineError>, Never>? in
                guard
                    var pending = held.inFlight[submissionID.rawValue],
                    let index = pending.metricWaiters.firstIndex(where: { entry in entry.id == waiterID })
                else {
                    return nil
                }
                let waiter = pending.metricWaiters.remove(at: index).continuation
                held.inFlight[submissionID.rawValue] = pending
                return waiter
            }
            cancelledWaiter?.resume(returning: .failure(MetalPipelineError(subject: "FrameRing", reason: .cancelled)))
        }
        return try outcome.get()
    }

    // --- [COMPLETION]

    internal func recordFeedback(ticket: UInt64, gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval, error: NSError?) {
        let completion = state.withLock { held -> CompletionResolution? in
            guard var entry = held.inFlight[ticket] else { return nil }
            entry.feedbackArrived = true
            entry.gpuStartTime = gpuStartTime
            entry.gpuEndTime = gpuEndTime
            entry.feedbackError = error
            if error != nil, held.faultedSubmission == nil {
                held.faultedSubmission = FrameSubmissionID(ticket)
            }
            held.inFlight[ticket] = entry
            return Self.tryResolve(ticket: ticket, in: &held)
        }
        if let completion {
            finishResolution(completion)
        }
    }

    internal func recordEventSignal(ticket: UInt64) {
        let completion = state.withLock { held -> CompletionResolution? in
            guard var entry = held.inFlight[ticket] else { return nil }
            entry.eventArrived = true
            held.inFlight[ticket] = entry
            return Self.tryResolve(ticket: ticket, in: &held)
        }
        if let completion {
            finishResolution(completion)
        }
    }

    private struct CompletionResolution {
        let outcome: Result<GPUCommitMetrics, MetalPipelineError>
        let releasedAllocations: [any MTLAllocation]
        let metricWaiters: [(id: UUID, continuation: CheckedContinuation<Result<GPUCommitMetrics, MetalPipelineError>, Never>)]
        let capacityWaiters: [(id: UUID, continuation: CheckedContinuation<Result<Void, MetalPipelineError>, Never>)]
        let capacityOutcome: Result<Void, MetalPipelineError>
    }

    private func commit(
        _ commandBuffer: any MTL4CommandBuffer,
        options: MTL4CommitOptions,
        drawable: (any CAMetalDrawable)?,
        presentation: DrawablePresentation,
    ) {
        guard let drawable else {
            commandQueue.commit([commandBuffer], options: options)
            return
        }
        commandQueue.waitForDrawable(drawable)
        commandQueue.commit([commandBuffer], options: options)
        commandQueue.signalDrawable(drawable)
        switch presentation {
            case .immediate: drawable.present()
            case .afterMinimumDuration(let duration): drawable.present(afterMinimumDuration: duration)
            case .manual: ()
        }
    }

    private static func tryResolve(ticket: UInt64, in held: inout RingState) -> CompletionResolution? {
        guard let entry = held.inFlight[ticket], entry.feedbackArrived, entry.eventArrived else {
            return nil
        }
        held.inFlight.removeValue(forKey: ticket)
        let submissionID = FrameSubmissionID(ticket)
        let metrics = GPUCommitMetrics(
            submissionID: submissionID,
            gpuStartTime: entry.gpuStartTime,
            gpuEndTime: entry.gpuEndTime,
            error: entry.feedbackError,
        )
        let pipelineError: MetalPipelineError? =
            entry.feedbackError.map { nsError in
                MetalPipelineError(subject: "FrameRing", reason: .submissionFailed(ticket, nsError))
            }
            ?? held.faultedSubmission.map { faulted in
                MetalPipelineError(subject: "FrameRing", reason: .ringFaulted(faulted.rawValue))
            }
        let outcome: Result<GPUCommitMetrics, MetalPipelineError> = pipelineError.map(Result.failure) ?? .success(metrics)
        held.completedMetrics[ticket] = outcome
        if ticket > UInt64(maxRetainedMetricHistory) {
            held.completedMetrics.removeValue(forKey: ticket - UInt64(maxRetainedMetricHistory))
        }

        let waiters: [(id: UUID, continuation: CheckedContinuation<Result<Void, MetalPipelineError>, Never>)]
        let capacityOutcome: Result<Void, MetalPipelineError>
        if let pipelineError {
            waiters = held.capacityWaiters
            held.capacityWaiters.removeAll(keepingCapacity: true)
            capacityOutcome = .failure(pipelineError)
        } else {
            held.availableIndices.append(entry.slotIndex)
            waiters = held.capacityWaiters.isEmpty ? [] : [held.capacityWaiters.removeFirst()]
            capacityOutcome = .success(())
        }
        return CompletionResolution(
            outcome: outcome,
            releasedAllocations: entry.retentions.allocations,
            metricWaiters: entry.metricWaiters,
            capacityWaiters: waiters,
            capacityOutcome: capacityOutcome,
        )
    }

    private func finishResolution(_ resolution: CompletionResolution) {
        residency.retireTransient(resolution.releasedAllocations)
        for waiter in resolution.capacityWaiters {
            waiter.continuation.resume(returning: resolution.capacityOutcome)
        }
        for waiter in resolution.metricWaiters {
            waiter.continuation.resume(returning: resolution.outcome)
        }
    }
}
