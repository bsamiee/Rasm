internal import Algorithms
internal import Concurrency
public import Dispatch
private import Encoding
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import QuartzCore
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

    public var gpuTime: CFTimeInterval { max(0, gpuEndTime - gpuStartTime - idleTime) }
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
        return earlier.map { earlier in
            let commands = chain(earlier, CollectionOfOne(last))
            let measured = commands.filter { command in command.gpuStartTime > 0 && command.gpuEndTime > command.gpuStartTime }.sorted { first, second in first.gpuStartTime < second.gpuStartTime }
            let start = measured.first?.gpuStartTime ?? 0
            let (end, idle) = measured.reduce((start, CFTimeInterval.zero)) { span, command -> (CFTimeInterval, CFTimeInterval) in
                (max(span.0, command.gpuEndTime), span.1 + max(0, command.gpuStartTime - span.0))
            }
            return GPUCommitMetrics(id: last.id, gpuStartTime: start, gpuEndTime: end, passTimings: commands.flatMap(\.passTimings), idleTime: idle)
        } ?? last
    }

    func following(_ commands: [GPUCommitMetrics]) -> Self {
        var submission = self
        submission.earlier = commands.isEmpty ? nil : commands
        return submission
    }

    static func awaitSuccess(of producers: [Self]) async throws(RenderingError) {
        try await producers.concurrentForEach(maxConcurrent: max(producers.count, 1)) { producer async throws(RenderingError) in _ = try await producer.result.value() }
    }
}

public final class FrameRing: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public static let standard = Self()

        public var depth: RingDepth = .triple
        public var label: String = String(describing: FrameRing.self)
        public var commandLimit: Duration = .seconds(Double(scheduling_pace.shared.timeout))
        public var passLimit: Int = 4_096
        public var scratch: ScratchArena.Configuration = .standard
        public var residency: QueueResidency.Configuration = .standard
        public var logState: (any MTLLogState)? = nil
        public var feedbackQueue: DispatchQueue? = nil

        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.depth, lhs.label, lhs.commandLimit, lhs.passLimit, lhs.scratch, lhs.residency) == (rhs.depth, rhs.label, rhs.commandLimit, rhs.passLimit, rhs.scratch, rhs.residency)
                && lhs.logState === rhs.logState && lhs.feedbackQueue === rhs.feedbackQueue
        }
    }

    private struct Place: ~Copyable {
        let slot: Int
        private let schedule: FrameSchedule
        private let clock: QueueClock
        private var owed: Int?
        private var turn: QueueClock.Turn?

        init(_ slot: Int, of schedule: FrameSchedule, pacedBy clock: QueueClock) { (self.slot, self.schedule, self.clock, owed) = (slot, schedule, clock, slot) }

        deinit {
            owed.map { slot in schedule.release(slot) }
            turn.map { turn in clock.leave(turn) }
        }

        mutating func enter(_ pace: scheduling_pace) async throws(RenderingError) { turn = try await clock.enter(pace) }

        mutating func claim(_ pace: scheduling_pace) -> QueueClock.Turn? {
            turn = clock.claim(pace).turn
            return turn
        }

        mutating func commit() throws(RenderingError) -> QueueClock.Turn {
            let committed = try clock.commit(RenderingError.require(turn, or: .unmet(.exclusiveFrame)))
            turn = committed
            return committed
        }

        mutating func handOver() { (owed, turn) = (nil, nil) }
    }

    private struct Recorder: ~Copyable {
        var tracker = BarrierTracker()
        var slots: [3 of FrameSlot?]
    }

    public var device: any MTLDevice { commandQueue.device }
    public let commandQueue: any MTL4CommandQueue
    public let residency: QueueResidency
    public let depth: RingDepth
    let history: FrameHistory
    let transients: TransientLease.Pools
    private let uploads: FieldUploads?
    private let passLimit: Int
    private let logState: (any MTLLogState)?
    private let fence: any MTLFence
    private let recorder: Mutex<Recorder>
    let turn = AsyncLock()
    private let feedbackQueue: DispatchQueue?
    private let schedule: FrameSchedule
    private let clock: QueueClock

    public convenience init(device: any MTLDevice, depth: RingDepth = .triple, label: String = Configuration.standard.label) throws(RenderingError) {
        try self.init(device: device, configuration: Configuration(depth: depth, label: label))
    }

    public convenience init(device: any MTLDevice, configuration: Configuration) throws(RenderingError) { try self.init(device: device, configuration: configuration, access: .process) }

    init(device: any MTLDevice, configuration: Configuration, access: GPUAccess, uploads: FieldUploads? = nil, planIntervals: Int = Renderer.Limits().planIntervals) throws(RenderingError) {
        try RenderingError.require(device.supportsFamily(.metal4), .metal4Unsupported)
        let descriptor = MTL4CommandQueueDescriptor()
        feedbackQueue = configuration.feedbackQueue
        unsafe descriptor.feedbackQueue = configuration.feedbackQueue
        descriptor.label = configuration.label
        commandQueue = try RenderingError.bridging(as: { error in .creationFailed(.commandQueue, error) }, { try device.makeMTL4CommandQueue(descriptor: descriptor) })
        fence = try RenderingError.require(device.makeFence(), or: .unavailable(.fence))
        residency = try QueueResidency(queue: commandQueue, configuration: configuration.residency)
        let pools = TransientLease.Pools(device: device, idleFrames: configuration.scratch.idleFrameRetention, planIntervals: planIntervals)
        let slots = try InlineArray<3, FrameSlot?> { index throws(RenderingError) in
            index < configuration.depth.rawValue ? try FrameSlot(index: index, configuration: configuration, pools: pools) : nil
        }
        recorder = Mutex(Recorder(slots: slots))
        self.uploads = uploads
        history = FrameHistory(device: device)
        transients = pools
        depth = configuration.depth
        passLimit = configuration.passLimit
        logState = configuration.logState
        clock = QueueClock(queue: commandQueue)
        schedule = FrameSchedule(depth: configuration.depth.rawValue, limit: configuration.commandLimit, access: access)
    }

    public var inFlightCount: Int { schedule.inFlightCount }
    public var faultedSubmissionID: GPUCommitMetrics.ID? { schedule.fault?.first }
    public var needsReplacement: Bool { schedule.fault?.reason == .internal }

    package var historyRevision: UInt64 { history.revision }

    func requireHistory(_ revision: UInt64) throws(RenderingError) {
        try schedule.fault.map { fault in RenderingError.ringFaulted(fault.first) }?.raise()
        try RenderingError.require(historyRevision == revision, .cancelled)
        try RenderingError.checkCancellation()
    }

    // --- [SUBMISSION]

    public func submit(
        drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [],
        signaling: [QueueEventSignal] = [], retainsResources: Bool = false, pace: scheduling_pace = scheduling_pace.frame, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        let request = SubmissionRequest(pace: pace, drawable: drawable, presentation: presentation, label: label, signaling: signaling, retainsResources: retainsResources)
        try await recoverFromFault()
        let revision = historyRevision
        try await GPUSubmission.awaitSuccess(of: producers)
        try await waitForEvents(waitingFor)
        return try await SubmissionWaits.retrying { waits async throws(RenderingError) in
            try await waitingForMemory { () async throws(RenderingError) in
                try await turn.withLock { () async throws(RenderingError) in try await submit(request, at: revision, collecting: waits, encode) }
            }
        }
    }

    public func trySubmit(
        drawable: (() -> (any CAMetalDrawable)?)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil, waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [],
        retainsResources: Bool = false, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission? {
        let request = SubmissionRequest(presentation: presentation, label: label, signaling: signaling, retainsResources: retainsResources)
        let sent = try waitingFor.allSatisfy(\.isSatisfied) ? turn.withLockIfAvailable { () throws(RenderingError) in try trySubmit(request, drawable: drawable, encode) } : nil
        return sent ?? nil
    }

    func submit(
        _ request: SubmissionRequest, at revision: UInt64, collecting waits: SubmissionWaits, _ encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        try requireHistory(revision)
        var place = Place(try await schedule.acquire(), of: schedule, pacedBy: clock)
        try await place.enter(request.pace)
        return try send(request, from: &place, collecting: waits) { graph throws(RenderingError) in
            try requireHistory(revision)
            try encode(&graph)
            try requireHistory(revision)
        }
    }

    func trySubmit(
        _ request: SubmissionRequest, drawable: (() -> (any CAMetalDrawable)?)?, collecting waits: SubmissionWaits = SubmissionWaits(), _ encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission? {
        switch try schedule.tryAcquire() {
        case nil: return nil
        case let slot?:
            var place = Place(slot, of: schedule, pacedBy: clock)
            let turn = place.claim(request.pace)
            var request = request
            request.drawable = turn.flatMap { _ in drawable?() }
            switch turn {
            case .some where drawable == nil || request.drawable != nil:
                do throws(RenderingError) { return try send(request, from: &place, collecting: waits, encode) } catch .unmet(.exclusiveFrame) { return nil }
            case .some, nil: return nil
            }
        }
    }

    private func send(
        _ request: SubmissionRequest, from place: inout Place, collecting waits: SubmissionWaits, _ encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission {
        let commands = try RenderingError.require(device.makeCommandBuffer(), or: .unavailable(.commandBuffer(place.slot)))
        let options = MTL4CommandBufferOptions()
        options.logState = logState
        var tracker = recorder.withLock { held in held.tracker }
        let next = schedule.nextSubmission
        tracker.beginSubmission(next.id, completedThrough: next.completed)
        var slot: FrameSlot =
            switch recorder.withLock({ [index = place.slot] held in held.slots[index].take() }) {
            case let slot?: consume slot
            case nil: throw .unavailable(.commandBuffer(place.slot))
            }
        slot.begin(commands, label: request.label, options: options)
        var graph = PassGraph(
            commandQueue: commandQueue, commandBuffer: commands, slot: slot, tracker: tracker, history: history, fence: fence, passLimit: passLimit, renderer: request.renderer,
            library: request.library)
        let answer = Deferred<GPUCommitMetrics, RenderingError>()
        let sent = Result { () throws(RenderingError) in
            try waits.collecting(on: request.renderer) { () throws(RenderingError) in try register(request, from: &graph, in: &place, answering: answer, encode) }
        }
        var recorded = graph.tracker
        let (plans, submitted) = (graph.plans, graph.submittedHistory)
        var returned: FrameSlot? = graph.slot
        switch sent {
        case .success: ()
        case .failure:
            returned?.discardFrame()
            plans.discard()
        }
        recorder.withLock { [index = place.slot] held in held.slots[index] = returned.take() }
        let (id, turn, retentions) = try sent.get()
        place.handOver()
        recorded.updateMappings(on: commandQueue)
        commit(commands, as: id, in: turn, request)
        recorder.withLock { held in held.tracker = recorded }
        plans.commit(in: history, isFinal: request.isFinal)
        PriorCommands.current?.include([answer])
        submitted.values.forEach { entry in entry.run() }
        schedule.published(id)
        return GPUSubmission(id: id, retentions: request.retainsResources ? retentions : nil, result: answer)
    }

    private func register(
        _ request: SubmissionRequest, from graph: inout PassGraph, in place: inout Place, answering answer: Deferred<GPUCommitMetrics, RenderingError>,
        _ encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> (GPUCommitMetrics.ID, QueueClock.Turn, SubmissionRetentions) {
        let commands = graph.commandBuffer
        func recorded() throws(RenderingError) -> (QueueClock.Turn, SubmissionRetentions, any MTLResidencySet) {
            defer { commands.endCommandBuffer() }
            try encode(&graph)
            let retentions = try graph.finish()
            let turn = try place.commit()
            let resident = try hold(retentions)
            commands.useResidencySet(resident)
            return (turn, retentions, resident)
        }
        let (turn, retentions, resident) = try recorded()
        let id = try schedule.begin(
            on: place.slot, publishing: true,
            answer: { [history, ended = request.ended, plans = graph.plans, measurements = graph.measurements] id, outcome in
                switch outcome {
                case .success(let feedback):
                    let timings = measurements?.resolve() ?? []
                    ended(feedback)
                    plans.finish(in: history)
                    answer.resolve(GPUCommitMetrics(id: id, gpuStartTime: feedback.start, gpuEndTime: feedback.end, passTimings: timings))
                case .failure(let error):
                    plans.fail(in: history)
                    answer.resolve(with: .failure(error))
                }
            }, signal: { [signals = request.isFinal ? request.signaling : []] in signals.forEach { signal in signal.event.signaledValue = signal.value } },
            retire: { [self, drawable = request.drawable, measurements = graph.measurements, part = request.isFinal ? nil : graph.plans] in
                part?.relinquish(.retired)
                withExtendedLifetime((self, commands, retentions, measurements, drawable)) { residency.release(resident, recycling: true) }
            })
        return (id, turn, retentions)
    }

    private func hold(_ retentions: SubmissionRetentions) throws(RenderingError) -> any MTLResidencySet {
        do throws(RenderingError) { return try residency.hold(retentions, recycling: true) } catch .unmet(.workingSet) {
            trim()
            return try residency.hold(retentions, recycling: true)
        }
    }

    private func commit(_ commands: any MTL4CommandBuffer, as id: GPUCommitMetrics.ID, in turn: QueueClock.Turn, _ request: SubmissionRequest) {
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { [schedule, clock, feedbackQueue] feedback in
            withExtendedLifetime(feedbackQueue) { schedule.complete(id, with: clock.land(turn, from: feedback.gpuStartTime, to: feedback.gpuEndTime, error: feedback.error as NSError?)) }
        }
        (request.isFirst ? request.drawable : nil).map(commandQueue.waitForDrawable)
        commandQueue.commit([commands], options: options)
        let drawable = request.isFinal ? request.drawable : nil
        drawable.map(commandQueue.signalDrawable)
        switch request.presentation {
        case .immediate: drawable?.present()
        case .afterMinimumDuration(let duration): drawable?.present(afterMinimumDuration: duration)
        case .manual: ()
        }
    }

    package func waitForEvents(_ waits: [QueueEventWait]) async throws(RenderingError) {
        let pending = waits.filter { wait in !wait.isSatisfied }
        try await pending.concurrentForEach(maxConcurrent: max(pending.count, 1)) { wait async throws(RenderingError) in
            let signaled = Deferred<Void, RenderingError>()
            wait.event.notify(.shared(), atValue: wait.value) { _, _ in signaled.resolve() }
            let reached: Void? = try await Task.withDeadline(in: wait.timeout) { () async throws(RenderingError) in try await signaled.value() }
            try RenderingError.require(reached != nil || wait.isSatisfied, .dependencyTimedOut(wait.value))
        }
    }

    // --- [MEMORY]

    func waitingForMemory<Value: Sendable>(_ submit: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await schedule.waitingForMemory(attempts: depth.rawValue, submit)
    }

    public func releaseIdleMemory() {
        switch turn.withLockIfAvailable(trim) {
        case .some: ()
        case nil: _ = Task { [weak self] in try? await self?.turn.withLock { self?.trim() } }
        }
    }

    private func trim() {
        let free = schedule.freeSlots
        residency.releaseIdleMemory()
        transients.removeAll()
        history.prepared.removeAll()
        let active = Renderer.active.flatMap { renderer in renderer.device === device ? renderer.fieldUploads : nil }
        (active ?? uploads ?? Renderer.sharedUploads(on: device))?.removeAll()
        recorder.withLock { held in free.forEach { index in held.slots[index]?.removeAll() } }
    }

    // --- [COMPLETION]

    func execute<Value>(at revision: UInt64, _ start: (@escaping @Sendable (NSError?) -> Void) -> Value) async throws(RenderingError) -> Value {
        let done = Deferred<FrameSchedule.Feedback, RenderingError>()
        let value = try await turn.withLock { () async throws(RenderingError) in
            var place = Place(try await schedule.acquire(), of: schedule, pacedBy: clock)
            try await place.enter(.frame)
            try requireHistory(revision)
            let committed = try place.commit()
            let id = try schedule.begin(on: place.slot, publishing: true, answer: { _, outcome in done.resolve(with: outcome) })
            place.handOver()
            let value = start { [self] error in schedule.complete(id, with: clock.land(committed, from: 0, to: 0, error: error)) }
            schedule.published(id)
            return value
        }
        _ = try await done.value()
        try requireHistory(revision)
        return value
    }

    func drained() async throws(RenderingError) { try await schedule.drained() }
    func waitForRetirement() async throws(RenderingError) { try await schedule.waitForRetirement() }

    public func recoverFromFault() async throws(RenderingError) {
        try await schedule.settled()
        switch schedule.fault {
        case nil: ()
        case .some:
            try await turn.withLock { () async throws(RenderingError) in
                let isCleared = try schedule.clearFault()
                recorder.withLock { held in held.tracker.discardHistory(when: isCleared) }
                (isCleared ? history : nil)?.removeAll()
            }
        }
    }
}

final class PriorCommands: Sendable {
    @TaskLocal static var current: PriorCommands?

    private let answers = Mutex<[Deferred<GPUCommitMetrics, RenderingError>]>([])

    func include(_ sent: [Deferred<GPUCommitMetrics, RenderingError>]) { answers.withLock { answers in answers += sent } }

    static func collecting<Value: Sendable>(_ body: () async throws(RenderingError) -> Value) async throws(RenderingError) -> (value: Value, commands: [GPUCommitMetrics]) {
        let prior = PriorCommands()
        let value = try await $current.withValue(prior) { await Result(catching: body) }.get()
        let answers = prior.answers.withLock(\.self)
        let commands = await answers.concurrentMap { answer in await answer.outcome().flatMap { outcome in try? outcome.get() } }.compactMap(\.self)
        current?.include(answers)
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
    var renderer: Renderer? = nil
    var library = Pass.Library.rendering
    var isFirst = true
    var isFinal = true
}
