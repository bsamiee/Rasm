internal import Concurrency
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

struct BackgroundRenderSnapshot<State: Equatable & Sendable>: Sendable {
    enum Program: Sendable {
        case direct(@Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(RenderingError) -> Void)
        case session(@Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
        case passes(Renderer, Bundle?, @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass])
    }

    var state: State
    var context: EffectContext
    var budget: EffectBudget
    var renderActivity: RenderActivity
    var configuration: MetalSurfaceConfiguration
    var visibleExtent: CGSize?
    var preparedLibrary: PipelineLibrary?
    var cadence: EffectPass.Cadence
    var nominalInterval: TimeInterval?
    var program: Program
    var observePresentation: (@Sendable (State, any CAMetalDrawable, SurfaceAttempt) -> Void)?

    var isActive: Bool { visibleExtent != nil && !renderActivity.isPaused && budget.permitsShaders && configuration.presentation != .onRequest(nil) }
    var residencyPolicy: ComputeEffectSession.ResidencyPolicy {
        switch (isActive, cadence) {
        case (false, _): .dormant
        case (true, .demand): .onDemand
        case (true, .display): .resident
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

final class BackgroundRenderDelegate<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    private struct PassJob: Sendable {
        let passes: [Pass]
        let renderer: Renderer
        let bundle: Bundle?
        let tick: SurfaceTick
        let active: BackgroundRenderSnapshot<State>
        let clock: SurfaceRenderClock
        let attempt: SurfaceAttempt
    }

    private struct Lifecycle: Sendable {
        var snapshot: BackgroundRenderSnapshot<State>
        var clock = SurfaceRenderClock()
        var circuitBreaker: GPUCircuitBreaker
        var error: RenderingError?
        var generation: UInt64 = 0
        var demand = SurfaceDemand()
        var encoding: SurfaceAttempt?
        var waitingForCapacity = false
        var recoveredGeneration: UInt64?
        var recovery: Task<Void, Never>?
        var wakeLink: (@Sendable () -> Void)?
        var workers: [Task<Void, Never>] = []
        var isStopped = false

        var needsFrame: Bool { !isStopped && snapshot.isActive && encoding == nil && recovery == nil && (snapshot.cadence == .display || demand.needsFrame) }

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
        self.lifecycle = Mutex(Lifecycle(snapshot: snapshot, circuitBreaker: GPUCircuitBreaker(frameBudgetSeconds: snapshot.configuration.frameBudgetSeconds)))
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

    func setWakeAction(_ wake: @escaping @Sendable () -> Void) { lifecycle.withLock { $0.wakeLink = wake } }

    var currentCircuitBreaker: GPUCircuitBreaker { lifecycle.withLock(\.circuitBreaker) }
    var lastError: RenderingError? { lifecycle.withLock(\.error) }

    func retry(_ attempt: SurfaceAttempt) -> Bool { lifecycle.withLock { $0.demand.retry(attempt) } }

    func update(_ snapshot: BackgroundRenderSnapshot<State>, invalidatingFrame: Bool, invalidatingPresentation: Bool) {
        lifecycle.withLock { current in
            let previous = current.snapshot
            current.snapshot = snapshot
            let budget = snapshot.configuration.frameBudgetSeconds
            current.circuitBreaker = budget == previous.configuration.frameBudgetSeconds ? current.circuitBreaker : GPUCircuitBreaker(frameBudgetSeconds: budget)
            let targetChanged =
                invalidatingPresentation || previous.visibleExtent != snapshot.visibleExtent || previous.configuration.presentation.normalized != snapshot.configuration.presentation.normalized
            current.clock = targetChanged || snapshot.budget.isPaused ? current.clock.paused : current.clock
            switch (targetChanged || !snapshot.isActive, invalidatingFrame || previous.cadence != snapshot.cadence) {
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

    func needsDisplayTick() -> Bool {
        lifecycle.withLock { current in
            let wantsFrame = current.needsFrame && requests.needsFrame(for: current.snapshot.configuration.presentation)
            let full = frameRing.inFlightCount >= current.snapshot.configuration.ringDepth.rawValue
            current.waitingForCapacity = wantsFrame && full
            return wantsFrame && !full
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let tick = SurfaceTick(update)
        let work = lifecycle.withLock { current -> (BackgroundRenderSnapshot<State>, SurfaceRenderClock, SurfaceAttempt)? in
            let active = current.snapshot
            let wantsFrame = current.needsFrame && requests.needsFrame(for: active.configuration.presentation)
            let atCapacity = wantsFrame && frameRing.inFlightCount >= active.configuration.ringDepth.rawValue
            let canStart =
                wantsFrame && !atCapacity && !tick.isStale && active.visibleExtent == tick.extent && current.clock.admits(tick, configuration: active.configuration)
                && (active.cadence == .demand || current.circuitBreaker.shouldAttemptFrame())
                && scheduler?.admit(id: surfaceID, targetTimestamp: tick.presentation, maxTicksPerTurn: active.configuration.executionPolicy.maxTicksPerTurn) != false
            let attempt = canStart ? SurfaceAttempt(generation: current.generation, revision: current.demand.revision) : nil
            current.encoding = attempt ?? current.encoding
            current.waitingForCapacity = atCapacity || (attempt == nil && current.waitingForCapacity)
            let pause = !wantsFrame || atCapacity ? true : attempt.map { _ in active.cadence == .demand }
            pause.map { link.isPaused = $0 }
            return attempt.map { (active, current.clock, $0) }
        }
        switch work {
        case (let active, let clock, let attempt)?:
            let (nextClock, context) = clock.advancing(to: tick, context: active.context, configuration: active.configuration, budget: active.budget, nominalInterval: active.nominalInterval)
            do throws(RenderingError) {
                let validate = { [requests] () throws(RenderingError) in try attempt.validate(tick, for: active.configuration.presentation, requests: requests) }
                func submitFrame(_ encode: (inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
                    let ticket = try tick.submit(on: frameRing, library: active.preparedLibrary, label: "Effects.MetalSurface.Background", validate: validate, encode: encode)
                    finishSubmission(ticket, active: active, tick: tick, clock: nextClock, attempt: attempt)
                }
                switch active.program {
                case .direct(let encode): try submitFrame { graph throws(RenderingError) in try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.state, context, active.budget) }
                case .session(let encode):
                    try submitFrame { graph throws(RenderingError) in
                        try session.useResidency(in: graph)
                        try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.state, context, active.budget, session)
                    }
                case .passes(let renderer, let bundle, let make):
                    let target = renderer.frame(for: tick.drawable.texture, at: context.time, on: frameRing)
                    let passes = try make(target, active.state, context, active.budget)
                    switch (passes.isEmpty, active.configuration.emptyFrame) {
                    case (true, .skip):
                        lifecycle.withLock { current in (current.encoding === attempt ? attempt : nil).map { current.demand.accept($0) } }
                        finishAttempt(attempt)
                    case (true, .clear):
                        let ticket = try tick.clear(on: frameRing, validate: validate)
                        finishSubmission(ticket, active: active, tick: tick, clock: nextClock, attempt: attempt)
                    case (false, _): passContinuation.yield(PassJob(passes: passes, renderer: renderer, bundle: bundle, tick: tick, active: active, clock: nextClock, attempt: attempt))
                    }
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
            let presentation = job.active.configuration.presentation
            let validate = { @Sendable [requests] () throws(RenderingError) in try job.attempt.validate(job.tick, for: presentation, requests: requests) }
            try validate()
            let ticket = try await job.renderer.submit(
                job.passes, on: frameRing, bundle: job.bundle, drawable: job.tick.drawable, presentation: .manual, label: "Effects.MetalSurface.Background", validate: validate)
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
                requests.claim(attempt, during: current.encoding, tick: tick, for: active.configuration.presentation).map { claimed in
                    current.clock = clock
                    current.demand.accept(claimed)
                    return claimed
                }
            }
            accepted.map { claimed in
                active.observePresentation?(active.state, tick.drawable, claimed)
                tick.present(transactionally: active.configuration.presentsWithTransaction)
            }
            completionContinuation.yield(SurfaceCompletion(ticket: ticket, ring: frameRing, session: session, attempt: attempt, available: tick.gpuTime))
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

    private func finish(_ result: Result<GPUCommitMetrics, RenderingError>, job: SurfaceCompletion) {
        let (wake, changed) = lifecycle.withLock { current -> ((@Sendable () -> Void)?, Bool) in
            let previousError = current.error
            switch result {
            case .failure:
                requests.retry(job.attempt)
                current.demand.retry(job.attempt)
            case .success(let metrics) where current.generation == job.attempt.generation:
                current.error = nil
                current.circuitBreaker.recordCommitDuration(max(0, metrics.gpuEndTime - metrics.gpuStartTime), available: job.available)
            case .success: ()
            }
            let wake = current.waitingForCapacity || current.snapshot.cadence == .demand && current.demand.needsFrame ? current.wakeLink : nil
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
            switch error.reason {
            case .cancelled: return false
            case _ where current.isStopped || current.generation != generation: return false
            default:
                let changed = current.error != error
                current.error = error
                current.circuitBreaker.recordCommitDuration(current.circuitBreaker.frameBudgetSeconds.nextUp)
                (current.encoding === attempt ? attempt : nil).map { current.demand.accept($0) }
                switch fault {
                case .some where current.recoveredGeneration != generation && current.recovery == nil:
                    current.recoveredGeneration = generation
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
        let (wake, changed) = lifecycle.withLock { current -> ((@Sendable () -> Void)?, Bool) in
            let previousError = current.error
            current.recovery = nil
            switch result {
            case _ where current.isStopped: return (nil, false)
            case _ where current.generation != generation: return (current.wakeLink, false)
            case .success:
                current.circuitBreaker.reset()
                current.error = nil
                current.demand.invalidate()
                return (current.wakeLink, previousError != nil)
            case .failure(let failure):
                current.error = failure
                return (nil, previousError != failure)
            }
        }
        (changed ? statusChanged : nil)?()
        wake?()
    }
}
