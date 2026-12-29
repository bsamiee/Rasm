internal import Concurrency
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import QuartzCore
public import SchedulingLayout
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
    public var passTimings: [PassTiming] = []
    public var idleTime: CFTimeInterval = 0

    public var gpuTime: CFTimeInterval { gpuEndTime - gpuStartTime - idleTime }
}

public struct GPUSubmission: Sendable {
    public let id: GPUCommitMetrics.ID
    public let retentions: SubmissionRetentions?
    private let result: Deferred<GPUCommitMetrics, RenderingError>
    private var earlier: [GPUCommitMetrics]?

    fileprivate init(id: GPUCommitMetrics.ID, retentions: SubmissionRetentions?, result: Deferred<GPUCommitMetrics, RenderingError>) {
        self.id = id
        self.retentions = retentions
        self.result = result
    }

    public func completion() async throws(RenderingError) -> GPUCommitMetrics {
        let last = try await result.value()
        return earlier.map { prior in
            let commands = (prior + [last]).sorted { left, right in left.gpuStartTime < right.gpuStartTime }
            let start = commands[0].gpuStartTime
            let (end, idleTime) = commands.reduce((start, CFTimeInterval.zero)) { held, command -> (CFTimeInterval, CFTimeInterval) in
                (max(held.0, command.gpuEndTime), held.1 + max(0, command.gpuStartTime - held.0))
            }
            return GPUCommitMetrics(id: last.id, gpuStartTime: start, gpuEndTime: end, passTimings: commands.flatMap(\.passTimings), idleTime: idleTime)
        } ?? last
    }

    func following(_ commands: [GPUCommitMetrics]) -> Self {
        var submission = self
        submission.earlier = commands.isEmpty ? nil : commands
        return submission
    }

    static func awaitSuccess(of producers: [Self]) async throws(RenderingError) {
        _ = try await producers.concurrentMap(maxConcurrent: max(producers.count, 1)) { producer async throws(RenderingError) in _ = try await producer.result.value() }
    }
}

final class PriorCommands: Sendable {
    @TaskLocal static var current: PriorCommands?

    private let ended = Mutex<[GPUCommitMetrics]>([])

    func append(_ commands: [GPUCommitMetrics]) { ended.withLock { ended in ended += commands } }

    static func collecting<Value: Sendable>(_ body: () async throws(RenderingError) -> Value) async throws(RenderingError) -> (value: Value, commands: [GPUCommitMetrics]) {
        let prior = PriorCommands()
        let value = try await $current.withValue(prior) { await Result { () async throws(RenderingError) in try await body() } }.get()
        let commands = prior.ended.withLock(\.self)
        current?.append(commands)
        return (value, commands)
    }
}

struct SubmissionRequest {
    var pace = scheduling_pace.frame
    var drawable: (any CAMetalDrawable)? = nil
    var presentation = DrawablePresentation.immediate
    var label: String? = nil
    var signaling: [QueueEventSignal] = []
    var retainsResources = false
    var ended: @Sendable (FrameSchedule.Feedback) -> Void = { _ in }
}

public final class FrameRing: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var depth: RingDepth = .triple
        public var label: String = "MetalPipeline.FrameRing"
        public var commandLimit: Duration = .seconds(Double(scheduling_pace.shared.timeout))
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

    private struct Recorder: ~Copyable {
        var tracker = BarrierTracker()
        var slots: [3 of FrameSlot?]
    }

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let residency: ResidencyLedger
    public let depth: RingDepth
    let history: FrameHistory
    let transients: TransientLease.Pools
    private let passLimit: Int
    private let logState: (any MTLLogState)?
    private let fence: any MTLFence
    private let recorder: Mutex<Recorder>
    private let programs = AsyncLock()
    private let programsWaiting = Atomic(0)
    private let schedule: FrameSchedule
    private let clock: QueueClock

    public convenience init(device: any MTLDevice, depth: RingDepth = .triple, label: String = "MetalPipeline.FrameRing") throws(RenderingError) {
        try self.init(device: device, configuration: Configuration(depth: depth, label: label))
    }

    public convenience init(device: any MTLDevice, configuration: Configuration) throws(RenderingError) { try self.init(device: device, configuration: configuration, access: .process) }

    init(device: any MTLDevice, configuration: Configuration, access: GPUAccess) throws(RenderingError) {
        switch device.supportsFamily(.metal4) {
        case true: ()
        case false: throw .metal4Unsupported
        }
        let descriptor = MTL4CommandQueueDescriptor()
        descriptor.label = configuration.label
        commandQueue = try RenderingError.bridging(as: { error in .creationFailed(.commandQueue, error) }, { try device.makeMTL4CommandQueue(descriptor: descriptor) })
        switch device.makeFence() {
        case let made?: fence = made
        case nil: throw .unavailable(.fence)
        }
        residency = try ResidencyLedger(device: device, queue: commandQueue, configuration: configuration.residency)
        let slots = try InlineArray<3, FrameSlot?> { index throws(RenderingError) in
            index < configuration.depth.rawValue ? try FrameSlot(device: device, index: index, label: configuration.label, scratch: configuration.scratch) : nil
        }
        recorder = Mutex(Recorder(slots: slots))
        self.device = device
        history = FrameHistory(device: device)
        transients = TransientLease.Pools(device: device, idleFrames: configuration.scratch.idleFrameRetention)
        depth = configuration.depth
        passLimit = configuration.passLimit
        logState = configuration.logState
        clock = QueueClock(queue: commandQueue)
        schedule = FrameSchedule(depth: configuration.depth.rawValue, limit: configuration.commandLimit, access: access)
    }

    public var inFlightCount: Int { schedule.inFlightCount }

    public var faultedSubmissionID: GPUCommitMetrics.ID? { schedule.fault?.first }

    public var needsReplacement: Bool { schedule.fault?.reason == .internal }

    // --- [SUBMISSION]

    public func submit(
        drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [],
        signaling: [QueueEventSignal] = [], retainsResources: Bool = false, pace: scheduling_pace = scheduling_pace.frame, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        let request = SubmissionRequest(pace: pace, drawable: drawable, presentation: presentation, label: label, signaling: signaling, retainsResources: retainsResources)
        try await GPUSubmission.awaitSuccess(of: producers)
        try await waitForEvents(waitingFor)
        return try await SubmissionWaits.retrying { compiling async throws(RenderingError) in
            try await inTurn { () async throws(RenderingError) in
                try await submit(request) { graph throws(RenderingError) in try compiling.collecting { () throws(RenderingError) in try encode(&graph) } }
            }
        }
    }

    public func trySubmit(
        drawable: (() -> (any CAMetalDrawable)?)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [],
        retainsResources: Bool = false, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission? {
        let request = SubmissionRequest(presentation: presentation, label: label, signaling: signaling, retainsResources: retainsResources)
        return waitingFor.allSatisfy(\.isSatisfied) ? try trySubmit(request, drawable: drawable, encode) : nil
    }

    func inTurn<Value>(_ program: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        programsWaiting.add(1, ordering: .acquiringAndReleasing)
        defer { programsWaiting.subtract(1, ordering: .acquiringAndReleasing) }
        return try await programs.withLock(program)
    }

    func submit(_ request: SubmissionRequest, _ encode: (inout PassGraph) throws(RenderingError) -> Void) async throws(RenderingError) -> GPUSubmission {
        try await recoverFromFault()
        let slot = try await schedule.acquire()
        let turn = try await Result { () async throws(RenderingError) in try await clock.enter(request.pace) }.mapError { error in
            schedule.release(slot)
            return error
        }.get()
        return try submit(request, in: turn, on: slot) { graph throws(RenderingError) in
            try RenderingError.checkCancellation()
            try encode(&graph)
            try RenderingError.checkCancellation()
        }
    }

    func trySubmit(_ request: SubmissionRequest, drawable: (() -> (any CAMetalDrawable)?)?, _ encode: (inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) -> GPUSubmission? {
        let slot = programsWaiting.load(ordering: .acquiring) == 0 ? try schedule.tryAcquire() : nil
        let target = slot == nil ? nil : drawable?()
        switch (slot, drawable, target) {
        case (nil, _, _): return nil
        case (let slot?, .some, nil):
            schedule.release(slot)
            return nil
        case (let slot?, _, _):
            var request = request
            request.drawable = target
            switch clock.claim(request.pace).turn {
            case let turn?: return try submit(request, in: turn, on: slot, encode)
            case nil:
                schedule.release(slot)
                return nil
            }
        }
    }

    private func submit(_ request: SubmissionRequest, in turn: QueueClock.Turn, on slot: Int, _ encode: (inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) -> GPUSubmission {
        var current = turn
        do throws(RenderingError) { return try recorder.withLock { held throws(RenderingError) in try submit(request, in: &current, on: slot, with: &held, encode) } } catch {
            schedule.release(slot)
            clock.leave(current)
            throw error
        }
    }

    private func submit(
        _ request: SubmissionRequest, in turn: inout QueueClock.Turn, on index: Int, with held: inout Recorder, _ encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission {
        let commands =
            switch device.makeCommandBuffer() {
            case let buffer?: buffer
            case nil: throw RenderingError.unavailable(.commandBuffer(index))
            }
        let options = MTL4CommandBufferOptions()
        options.logState = logState
        var tracker = held.tracker
        tracker.beginSubmission(completedThrough: schedule.completedThrough.rawValue)
        var slot: FrameSlot =
            switch held.slots[index].take() {
            case let available?: consume available
            case nil: throw .unavailable(.commandBuffer(index))
            }
        slot.begin(commands, label: request.label, options: options)
        var graph = PassGraph(commandQueue: commandQueue, commandBuffer: commands, slot: slot, tracker: tracker, history: history, fence: fence, passLimit: passLimit)
        let recorded = Result { () throws(RenderingError) in
            defer { commands.endCommandBuffer() }
            try encode(&graph)
            let retentions = try graph.finish()
            turn = try clock.commit(turn)
            let resident = try residency.hold(retentions)
            commands.useResidencySet(resident)
            return (retentions: retentions, resident: resident)
        }
        let (recordedTracker, measurements, submitted) = (graph.tracker, graph.measurements, graph.submittedHistory)
        let plans = graph.plans
        slot = graph.slot
        switch recorded {
        case .success: ()
        case .failure: slot.discardFrame()
        }
        held.slots[index] = consume slot
        let (retentions, resident) = try recorded.get()
        let result = Deferred<GPUCommitMetrics, RenderingError>()
        let ticket = try schedule.begin(
            on: index,
            answer: { [history, ended = request.ended, prior = PriorCommands.current] id, outcome in
                let metrics = outcome.map { feedback in
                    let metrics = GPUCommitMetrics(id: id, gpuStartTime: feedback.start, gpuEndTime: feedback.end, passTimings: measurements?.resolve() ?? [])
                    ended(feedback)
                    prior?.append([metrics])
                    plans.finish(in: history)
                    return metrics
                }
                result.resolve(with: metrics)
            }, signal: { [signaling = request.signaling] in signaling.forEach { signal in signal.event.signaledValue = max(signal.event.signaledValue, signal.value) } },
            retire: { [self] in withExtendedLifetime((self, commands, retentions, measurements)) { residency.release(resident) } })
        held.tracker = recordedTracker
        plans.mappings.values.forEach { texture, pages in pages.map(texture, on: commandQueue) }
        plans.commit(in: history)
        commit(commands, as: ticket, in: turn, presenting: request.drawable, request.presentation)
        submitted.values.forEach { $0() }
        return GPUSubmission(id: ticket, retentions: request.retainsResources ? retentions : nil, result: result)
    }

    private func commit(_ commands: any MTL4CommandBuffer, as ticket: GPUCommitMetrics.ID, in turn: QueueClock.Turn, presenting drawable: (any CAMetalDrawable)?, _ presentation: DrawablePresentation)
    {
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { [schedule, clock] feedback in
            schedule.complete(ticket, with: clock.land(turn, from: feedback.gpuStartTime, to: feedback.gpuEndTime, error: feedback.error as NSError?))
        }
        drawable.map(commandQueue.waitForDrawable)
        commandQueue.commit([commands], options: options)
        drawable.map(commandQueue.signalDrawable)
        switch presentation {
        case .immediate: drawable?.present()
        case .afterMinimumDuration(let duration): drawable?.present(afterMinimumDuration: duration)
        case .manual: ()
        }
    }

    // --- [DEPENDENCIES]

    package func waitForEvents(_ waits: [QueueEventWait]) async throws(RenderingError) {
        let pending = waits.filter { !$0.isSatisfied }
        _ = try await pending.concurrentMap(maxConcurrent: max(pending.count, 1)) { wait async throws(RenderingError) in
            let signaled = Deferred<Void, RenderingError>()
            wait.event.notify(.shared(), atValue: wait.value) { _, _ in signaled.resolve() }
            let reached: Void? = try await Task.withDeadline(in: wait.timeout) { () async throws(RenderingError) in try await signaled.value() }
            switch reached {
            case nil where !wait.isSatisfied: throw .dependencyTimedOut(wait.value)
            case .some, nil: ()
            }
        }
    }

    // --- [MEMORY]

    func waitingForMemory<Value: Sendable>(_ submit: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await schedule.waitingForMemory(attempts: depth.rawValue, submit)
    }

    public func releaseIdleMemory() {
        transients.removeAll()
        history.prepared.removeAll()
        recorder.withLock { held in held.slots.indices.forEach { index in held.slots[index]?.removeAll() } }
    }

    // --- [COMPLETION]

    func drained() async throws(RenderingError) { try await schedule.drained() }

    public func recoverFromFault() async throws(RenderingError) {
        try await schedule.settled()
        try recorder.withLock { held throws(RenderingError) in
            switch try schedule.clearFault() {
            case false: ()
            case true:
                held.tracker.discardHistory()
                history.removeAll()
            }
        }
    }
}
