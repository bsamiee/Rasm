internal import Concurrency
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct BackgroundRenderSnapshot<State: Equatable & Sendable>: Sendable {
    let state: State
    let cadence: EffectPass.Cadence
    let program: MetalSurfaceProgram<State>.Background
    let execution: MetalSurfaceExecutionPolicy
    let context: EffectContext
    let budget: EffectBudget
    let renderActivity: RenderActivity
    let configuration: MetalSurfaceConfiguration
    let visibleExtent: CGSize?
    let drawnExtent: CGSize
    let pixels: PixelContract
    let prepared: (renderer: Renderer, library: PipelineLibrary?)?
    let nominalInterval: TimeInterval?
    let observePresentation: (@Sendable (State, any CAMetalDrawable, SurfaceAttempt) -> Void)?

    var isActive: Bool { visibleExtent != nil && !renderActivity.isPaused && budget.permitsShaders && cadence != .request(nil) }
    var isContinuous: Bool { cadence.resolved(in: budget) == .display }
    var residencyPolicy: ComputeEffectSession.ResidencyPolicy { cadence.resolved(in: budget).residencyPolicy(isActive: isActive) }
}

final class BackgroundRenderDelegate<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    private struct PassJob: Sendable {
        let passes: [Pass]
        let renderer: Renderer
        let bundle: ShaderBundle?
        let tick: SurfaceTick
        let active: BackgroundRenderSnapshot<State>
        let clock: SurfaceRenderClock
        let attempt: SurfaceAttempt
    }

    private struct Lifecycle: Sendable {
        var snapshot: BackgroundRenderSnapshot<State>
        var clock = SurfaceRenderClock()
        var pacing: FramePacing
        var error: RenderingError?
        var generation: UInt64 = 0
        var demand = SurfaceDemand()
        var encoding: SurfaceAttempt?
        var waitingForCapacity = false
        var recovery: Task<Void, Never>?
        var wakeLink: (@Sendable () -> Void)?
        var workers: [Task<Void, Never>] = []
        var isStopped = false

        var needsFrame: Bool { !isStopped && snapshot.isActive && encoding == nil && recovery == nil && (snapshot.isContinuous || demand.needsFrame) }

        var framesInFlight: Int {
            let depth = snapshot.configuration.ringDepth.rawValue
            return snapshot.isContinuous ? pacing.framesInFlight(of: depth) : depth
        }

        mutating func advanceGeneration() {
            generation &+= 1
            demand.invalidate()
            encoding.take()?.invalidate()
            waitingForCapacity = false
        }
    }

    let frameRing: FrameRing
    let session: ComputeEffectSession
    private let surfaceID: UUID
    private let scheduler: SharedTickScheduler?
    private let requests: SurfacePresentationRequests
    private let statusChanged: @Sendable () -> Void
    private let lifecycle: Mutex<Lifecycle>
    private let completionContinuation: AsyncStream<SurfaceCompletion>.Continuation
    private let passContinuation: AsyncStream<PassJob>.Continuation

    init(
        id: UUID, snapshot: BackgroundRenderSnapshot<State>, frameRing: FrameRing, session: ComputeEffectSession, requests: SurfacePresentationRequests, scheduler: SharedTickScheduler?,
        statusChanged: @escaping @Sendable () -> Void
    ) {
        self.surfaceID = id
        self.frameRing = frameRing
        self.session = session
        self.requests = requests
        self.scheduler = scheduler
        self.statusChanged = statusChanged
        self.lifecycle = Mutex(Lifecycle(snapshot: snapshot, pacing: FramePacing(limits: snapshot.configuration.pacing)))
        let (completionStream, completionContinuation) = AsyncStream.makeStream(of: SurfaceCompletion.self)
        let (passStream, passContinuation) = AsyncStream.makeStream(of: PassJob.self, bufferingPolicy: .bufferingNewest(1))
        self.completionContinuation = completionContinuation
        self.passContinuation = passContinuation
        super.init()
        let completionWorker = Task<Void, Never> { [weak self] in
            await completionStream.forEach { job in
                let result = await Result { () async throws(RenderingError) in try await job.ticket.completion() }
                self?.finish(result, job: job)
            }
        }
        let passWorker = Task<Void, Never> { [weak self] in await passStream.forEach { job in await self?.executePassJob(job) } }
        lifecycle.withLock { $0.workers = [completionWorker, passWorker] }
    }

    deinit {
        passContinuation.finish()
        completionContinuation.finish()
    }

    var currentPacing: FramePacing { lifecycle.withLock(\.pacing) }
    var lastError: RenderingError? { lifecycle.withLock(\.error) }
    var isRecovering: Bool { lifecycle.withLock { current in current.recovery != nil } }

    // --- [LIFECYCLE]

    func setWakeAction(_ wake: @escaping @Sendable () -> Void) { lifecycle.withLock { $0.wakeLink = wake } }

    func update(_ snapshot: BackgroundRenderSnapshot<State>, invalidatingFrame: Bool, invalidatingPresentation: Bool) {
        lifecycle.withLock { current in
            let previous = current.snapshot
            current.snapshot = snapshot
            current.pacing = previous.configuration.pacing == snapshot.configuration.pacing ? current.pacing : FramePacing(limits: snapshot.configuration.pacing)
            snapshot.nominalInterval.map { interval in current.pacing.target(interval) }
            let targetChanged = invalidatingPresentation || (previous.visibleExtent, previous.drawnExtent) != (snapshot.visibleExtent, snapshot.drawnExtent)
            current.clock = targetChanged || snapshot.budget.isPaused ? current.clock.paused : current.clock
            switch (targetChanged || !snapshot.isActive, invalidatingFrame) {
            case (true, _): current.advanceGeneration()
            case (false, true): current.demand.invalidate()
            case (false, false): ()
            }
        }
        session.setResidencyPolicy(snapshot.residencyPolicy)
    }

    func stop() {
        let tasks = lifecycle.withLock { current in
            current.isStopped = true
            current.wakeLink = nil
            current.advanceGeneration()
            let workers = current.workers
            current.workers = []
            return workers + (current.recovery.take().map { [$0] } ?? [])
        }
        passContinuation.finish()
        completionContinuation.finish()
        tasks.forEach { $0.cancel() }
        session.endResidency()
    }

    // --- [FRAMES]

    func needsDisplayTick() -> Bool {
        lifecycle.withLock { current in
            let wantsFrame = current.needsFrame && requests.needsFrame(for: current.snapshot.cadence)
            let full = frameRing.inFlightCount >= current.framesInFlight
            current.waitingForCapacity = wantsFrame && full
            return wantsFrame && !full
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let tick = SurfaceTick(update)
        let work = lifecycle.withLock { current -> (BackgroundRenderSnapshot<State>, SurfaceRenderClock, SurfaceAttempt)? in
            let active = current.snapshot
            let wantsFrame = current.needsFrame && requests.needsFrame(for: active.cadence)
            let atCapacity = wantsFrame && frameRing.inFlightCount >= current.framesInFlight
            let canStart =
                wantsFrame && !atCapacity && !tick.isStale && active.visibleExtent == tick.extent
                && current.clock.admits(presentation: tick.presentation, configuration: active.configuration, pacing: active.isContinuous ? current.pacing : nil)
                && scheduler?.admit(id: surfaceID, targetTimestamp: tick.presentation, maxTicksPerTurn: active.execution.maxTicksPerTurn) != false
            let attempt = canStart ? SurfaceAttempt(generation: current.generation, revision: current.demand.revision, content: requests.content, begun: CACurrentMediaTime()) : nil
            current.encoding = attempt ?? current.encoding
            current.waitingForCapacity = atCapacity || (attempt == nil && current.waitingForCapacity)
            let pause = !wantsFrame || atCapacity ? true : attempt.map { _ in !active.isContinuous }
            pause.map { link.isPaused = $0 }
            return attempt.map { (active, current.clock, $0) }
        }
        switch work {
        case (let active, let clock, let attempt)?:
            let (nextClock, context) = clock.advancing(to: tick, context: active.context, configuration: active.configuration, budget: active.budget, nominalInterval: active.nominalInterval)
            do throws(RenderingError) {
                let validate = { [requests] () throws(RenderingError) in try attempt.validate(for: active.cadence, requests: requests) }
                func submitFrame(_ encode: (inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
                    let ticket = try tick.submit(on: frameRing, library: active.prepared?.library, label: active.configuration.label, validate: validate, encode: encode)
                    finishSubmission(ticket, active: active, tick: tick, clock: nextClock, attempt: attempt)
                }
                switch (active.program, active.prepared?.renderer) {
                case (.encoder(let encode), _):
                    try submitFrame { graph throws(RenderingError) in try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.state, context, active.budget) }
                case (.session(let encode), _):
                    try submitFrame { graph throws(RenderingError) in
                        try session.useResidency(in: graph)
                        try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.state, context, active.budget, session)
                    }
                case (.passes(let bundle, let make), let renderer?):
                    let target = try tick.frame(at: context.time, drawing: active.drawnExtent, by: renderer, on: frameRing, upscaling: active.pixels.upscaling)
                    let made = try make(target.frame, active.state, context, active.budget)
                    let passes = made.isEmpty ? [] : made + target.finish
                    switch (passes.isEmpty, active.configuration.emptyFrame) {
                    case (true, .skip):
                        lifecycle.withLock { current in (current.encoding === attempt ? attempt : nil).map { current.demand.accept($0) } }
                        finishAttempt(attempt)
                    case (true, .clear):
                        let ticket = try tick.clear(on: frameRing, validate: validate)
                        finishSubmission(ticket, active: active, tick: tick, clock: nextClock, attempt: attempt)
                    case (false, _): passContinuation.yield(PassJob(passes: passes, renderer: renderer, bundle: bundle, tick: tick, active: active, clock: nextClock, attempt: attempt))
                    }
                case (.passes, nil): finishAttempt(attempt)
                }
            } catch {
                recordFailure(error, attempt: attempt)
                finishAttempt(attempt)
            }
        case nil: ()
        }
    }

    private func executePassJob(_ job: PassJob) async {
        do throws(RenderingError) {
            let validate = { @Sendable [requests] () throws(RenderingError) in try job.attempt.validate(for: job.active.cadence, requests: requests) }
            try validate()
            let ticket = try await job.renderer.submit(
                job.passes, on: frameRing, bundle: job.bundle, drawable: job.tick.drawable, presentation: .manual, label: job.active.configuration.label, validate: validate)
            finishSubmission(ticket, active: job.active, tick: job.tick, clock: job.clock, attempt: job.attempt)
        } catch {
            recordFailure(error, attempt: job.attempt)
            finishAttempt(job.attempt)
        }
    }

    private func finishSubmission(_ ticket: GPUSubmission?, active: BackgroundRenderSnapshot<State>, tick: SurfaceTick, clock: SurfaceRenderClock, attempt: SurfaceAttempt) {
        switch ticket {
        case let ticket?:
            let accepted = lifecycle.withLock { current in
                requests.claim(attempt, during: current.encoding, for: active.cadence).map { claimed in
                    current.clock = clock
                    current.demand.accept(claimed)
                    return claimed
                }
            }
            accepted.map { claimed in
                active.observePresentation?(active.state, tick.drawable, claimed)
                tick.present(transactionally: active.configuration.presentsWithTransaction)
            }
            completionContinuation.yield(SurfaceCompletion(ticket: ticket, ring: frameRing, session: session, attempt: attempt, encoded: CACurrentMediaTime() - attempt.begun))
        case nil: ()
        }
        finishAttempt(attempt)
    }

    private func finishAttempt(_ attempt: SurfaceAttempt) {
        let wake = lifecycle.withLock { current -> (@Sendable () -> Void)? in
            let matching = current.encoding === attempt
            current.encoding = matching ? nil : current.encoding
            return matching ? current.wakeLink : nil
        }
        wake?()
    }

    func retry(_ attempt: SurfaceAttempt) -> Bool { lifecycle.withLock { $0.demand.retry(attempt) } }

    // --- [COMPLETION]

    private func finish(_ result: Result<GPUCommitMetrics, RenderingError>, job: SurfaceCompletion) {
        requests.recordFaults { faults in
            switch result {
            case .success: faults.complete()
            case .failure(let error): faults.fail(error, of: job.attempt.content)
            }
        }
        let (wake, changed) = lifecycle.withLock { current -> ((@Sendable () -> Void)?, Bool) in
            let previousError = current.error
            switch result {
            case .failure:
                requests.retry(job.attempt)
                current.demand.retry(job.attempt)
            case .success(let metrics) where current.generation == job.attempt.generation:
                current.error = nil
                current.pacing.record(max(metrics.gpuEndTime - metrics.gpuStartTime, job.encoded), at: CACurrentMediaTime())
            case .success: ()
            }
            let wake = current.waitingForCapacity || !current.snapshot.isContinuous && current.demand.needsFrame ? current.wakeLink : nil
            return (wake, current.error != previousError)
        }
        switch result {
        case .failure(let error): recordFailure(error, attempt: job.attempt)
        case .success: ()
        }
        (changed ? statusChanged : nil)?()
        wake?()
    }

    private func recordFailure(_ error: RenderingError, attempt: SurfaceAttempt) {
        let generation = attempt.generation
        let fault = frameRing.faultedSubmissionID
        let changed = lifecycle.withLock { current -> Bool in
            switch error {
            case .cancelled: return false
            case _ where current.isStopped || current.generation != generation: return false
            default:
                let changed = current.error != error
                current.error = error
                current.pacing.rest(at: CACurrentMediaTime())
                (current.encoding === attempt ? attempt : nil).map { current.demand.accept($0) }
                switch fault {
                case .some where current.recovery == nil:
                    requests.recordFaults { faults in faults.recover(from: error) }
                    current.recovery = Task { [weak self, frameRing] in
                        let result = await Result { () async throws(RenderingError) in try await frameRing.recoverFromFault() }
                        self?.finishRecovery(result, generation: generation)
                    }
                default: ()
                }
                return changed
            }
        }
        (changed ? statusChanged : nil)?()
    }

    private func finishRecovery(_ result: Result<Void, RenderingError>, generation: UInt64) {
        let wake = lifecycle.withLock { current -> (@Sendable () -> Void)? in
            current.recovery = nil
            switch result {
            case _ where current.isStopped: return nil
            case .success where current.generation != generation: return current.wakeLink
            case .success:
                current.error = nil
                current.demand.invalidate()
                return current.wakeLink
            case .failure(let failure):
                requests.recordFaults { faults in faults.refuse(failure) }
                current.error = failure
                return nil
            }
        }
        statusChanged()
        wake?()
    }
}
