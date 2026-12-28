internal import Concurrency
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceSnapshot<State: Equatable & Sendable>: Sendable {
    let content: MetalSurfaceContent<State>
    let context: EffectContext
    let budget: EffectBudget
    let renderActivity: RenderActivity
    let configuration: MetalSurfaceConfiguration
    let visibleExtent: CGSize?
    let drawnExtent: CGSize
    let prepared: Renderer?
    let nominalInterval: TimeInterval?
    let willPresent: @MainActor @Sendable (_ isLatest: Bool) -> Void
    let heldTime: Double?
    let observePresentation: (@Sendable (any CAMetalDrawable, SurfaceAttempt, @escaping @Sendable (TimeInterval?) -> SurfacePresentation<State>) -> Void)?

    var isActive: Bool { visibleExtent != nil && !renderActivity.isPaused && budget.permitsShaders && content.cadence != .request(nil) }
    var isContinuous: Bool { content.cadence.resolved(in: budget) == .display }
}

final class SurfaceRenderer<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    private struct Draft: Sendable {
        let tick: SurfaceTick
        let snapshot: SurfaceSnapshot<State>
        let clock: SurfaceRenderClock
        let context: EffectContext
        let attempt: SurfaceAttempt
    }

    private struct Held: Sendable {
        var snapshot: SurfaceSnapshot<State>
        var clock: SurfaceRenderClock
        var pacing: FramePacing
        var schedule = SurfaceSchedule()
        var error: RenderingError?
        var wakeLink: (@Sendable () -> Void)?
        var completions: Task<Void, Never>?
        var submission: Task<Void, Never>?
        var recovery: Task<Void, Never>?

        var framesInFlight: Int {
            let depth = snapshot.configuration.ringDepth.rawValue
            return snapshot.isContinuous ? pacing.framesInFlight(of: depth) : depth
        }

        func wantsFrame(_ requests: SurfacePresentationRequests) -> Bool {
            snapshot.isActive && schedule.wantsFrame(isContinuous: snapshot.isContinuous) && requests.needsFrame(for: snapshot.content.cadence)
        }
    }

    private let id: UUID
    private let ring: FrameRing
    private let session: ComputeEffectSession
    private let scheduler: SharedTickScheduler?
    private let requests: SurfacePresentationRequests
    private let statusChanged: @Sendable () -> Void
    private let held: Mutex<Held>
    private let completions: AsyncStream<SurfaceCompletion>.Continuation

    init(
        id: UUID, snapshot: SurfaceSnapshot<State>, ring: FrameRing, session: ComputeEffectSession, requests: SurfacePresentationRequests, scheduler: SharedTickScheduler?,
        resuming progress: (clock: SurfaceRenderClock, pacing: FramePacing), statusChanged: @escaping @Sendable () -> Void
    ) {
        self.id = id
        self.ring = ring
        self.session = session
        self.requests = requests
        self.scheduler = scheduler
        self.statusChanged = statusChanged
        var pacing = progress.pacing
        pacing.target(snapshot.nominalInterval, limits: snapshot.configuration.pacing)
        held = Mutex(Held(snapshot: snapshot, clock: progress.clock, pacing: pacing))
        let (stream, continuation) = AsyncStream.makeStream(of: SurfaceCompletion.self)
        completions = continuation
        super.init()
        let worker = Task<Void, Never> { [weak self] in
            await stream.forEach { job in
                let result = await Result { () async throws(RenderingError) in try await job.ticket.completion() }
                self?.complete(job, result)
            }
        }
        held.withLock { current in current.completions = worker }
    }

    deinit { completions.finish() }

    var currentPacing: FramePacing { held.withLock(\.pacing) }
    var lastError: RenderingError? { held.withLock(\.error) }
    var isRecovering: Bool { held.withLock(\.schedule.isRecovering) }

    var awaitsFrame: Bool {
        held.withLock { current in current.snapshot.isActive && current.schedule.awaitsFrame(isContinuous: current.snapshot.isContinuous) && requests.needsFrame(for: current.snapshot.content.cadence)
        }
    }

    // --- [LIFECYCLE]

    func setWakeAction(_ wake: @escaping @Sendable () -> Void) { held.withLock { current in current.wakeLink = wake } }

    func update(_ snapshot: SurfaceSnapshot<State>, invalidatingFrame: Bool, invalidatingPresentation: Bool) {
        held.withLock { current in
            let previous = current.snapshot
            current.snapshot = snapshot
            current.pacing.target(snapshot.nominalInterval, limits: snapshot.configuration.pacing)
            let targetChanged = invalidatingPresentation || (previous.visibleExtent, previous.drawnExtent) != (snapshot.visibleExtent, snapshot.drawnExtent)
            current.clock = targetChanged || snapshot.budget.isPaused ? current.clock.paused : current.clock
            switch (targetChanged || !snapshot.isActive, invalidatingFrame) {
            case (true, _): current.schedule.replaceTarget()
            case (false, true): current.schedule.invalidate()
            case (false, false): ()
            }
        }
        session.isResident = snapshot.isActive && snapshot.isContinuous
    }

    func stop() -> (clock: SurfaceRenderClock, pacing: FramePacing) {
        let (progress, tasks) = held.withLock { current in
            current.schedule.stop()
            current.wakeLink = nil
            return ((current.clock.paused, current.pacing), [current.completions.take(), current.submission.take(), current.recovery.take()])
        }
        completions.finish()
        tasks.forEach { task in task?.cancel() }
        session.isResident = false
        return progress
    }

    func retry(_ attempt: SurfaceAttempt) -> Bool { held.withLock { current in current.schedule.retry(attempt) } }

    func isLatest(_ attempt: SurfaceAttempt) -> Bool { held.withLock { current in current.schedule.isLatest(attempt) } }

    // --- [FRAMES]

    func needsDisplayTick() -> Bool { held.withLock { current in current.schedule.hasRoom(for: current.wantsFrame(requests), inFlight: ring.inFlightCount, of: current.framesInFlight) } }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let tick = SurfaceTick(update)
        let draft = held.withLock { current -> Draft? in
            let active = current.snapshot
            let hasRoom = current.schedule.hasRoom(for: current.wantsFrame(requests), inFlight: ring.inFlightCount, of: current.framesInFlight)
            let starts =
                hasRoom && !tick.isStale && active.visibleExtent == tick.extent
                && current.clock.admits(presentation: tick.presentation, configuration: active.configuration, pacing: active.isContinuous ? current.pacing : nil)
                && scheduler?.admit(id: id, targetTimestamp: tick.presentation, maxTicksPerTurn: active.content.program.execution?.maxTicksPerTurn ?? .max) != false
            let attempt = starts ? current.schedule.begin(content: requests.content, at: CACurrentMediaTime()) : nil
            link.isPaused = !hasRoom || (attempt != nil && !active.isContinuous)
            return attempt.map { attempt in
                let (clock, context) = current.clock.advancing(
                    to: tick, context: active.context, configuration: active.configuration, budget: active.budget, nominalInterval: active.nominalInterval, held: active.heldTime)
                return Draft(tick: tick, snapshot: active, clock: clock, context: context, attempt: attempt)
            }
        }
        draft.map(draw)
    }

    private func draw(_ draft: Draft) {
        let (tick, active) = (draft.tick, draft.snapshot)
        let label = active.configuration.label
        let validate = { () throws(RenderingError) in try self.validate(draft) }
        do throws(RenderingError) {
            switch (active.content.program.unisolated, active.prepared) {
            case (.encoder(let encode), _):
                let submission = try tick.submit(on: ring, label: label, validate: validate) { graph throws(RenderingError) in
                    try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.content.state, draft.context, active.budget)
                }
                finish(draft, submission)
            case (.session(let encode), _):
                session.needsFrame = false
                let submission = try tick.submit(on: ring, label: label, validate: validate) { graph throws(RenderingError) in
                    try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.content.state, draft.context, active.budget, session)
                }
                finish(draft, submission)
            case (.passes(let bundle, let make), let renderer?):
                let target = try tick.frame(at: draft.context.time, drawing: active.drawnExtent, by: renderer, on: ring, upscaling: active.configuration.pixels.upscaling)
                let passes = try make(target.frame, active.content.state, draft.context, active.budget)
                switch (passes.isEmpty, active.configuration.emptyFrame) {
                case (true, .skip):
                    let isLatest = held.withLock { current in
                        current.clock = current.schedule.encoding === draft.attempt ? draft.clock : current.clock
                        current.schedule.accept(draft.attempt)
                        return current.schedule.isLatest(draft.attempt)
                    }
                    end(draft.attempt)
                    Task { @MainActor in active.willPresent(isLatest) }
                case (true, .clear): finish(draft, try tick.clear(on: ring, validate: validate))
                case (false, _):
                    switch try renderer.trySubmit(passes + target.finish, on: ring, bundle: bundle, drawable: tick.drawable, label: label, validate: validate) {
                    case .submitted(let submission): finish(draft, submission)
                    case .skipped: end(draft.attempt)
                    case .mustWait: submit(passes + target.finish, of: draft, by: renderer, bundle: bundle)
                    }
                }
            case (.passes, nil): end(draft.attempt)
            }
        } catch .unmet(.preparedPipeline) { end(draft.attempt) } catch { fail(error, draft.attempt) }
    }

    private func validate(_ draft: Draft) throws(RenderingError) { try draft.attempt.validate(for: draft.snapshot.content.cadence, requests: requests) }

    private func submit(_ passes: [Pass], of draft: Draft, by renderer: Renderer, bundle: ShaderBundle?) {
        let task = Task<Void, Never> { [weak self, ring, requests] in
            let result = await Result { () async throws(RenderingError) in
                try await renderer.submit(
                    passes, on: ring, bundle: bundle, drawable: draft.tick.drawable, presentation: .manual, label: draft.snapshot.configuration.label,
                    validate: { () throws(RenderingError) in try draft.attempt.validate(for: draft.snapshot.content.cadence, requests: requests) })
            }
            switch (result, draft.snapshot.content.program.execution) {
            case (.failure(let error), _): self?.fail(error, draft.attempt)
            case (.success(let submission), nil): await self?.finishOnMain(draft, submission)
            case (.success(let submission), .some): self?.finish(draft, submission)
            }
        }
        let earlier = held.withLock { current in
            let earlier = current.submission
            current.submission = task
            return earlier
        }
        earlier?.cancel()
    }

    private func finish(_ draft: Draft, _ submission: GPUSubmission?) {
        let (active, attempt) = (draft.snapshot, draft.attempt)
        submission.map { submission in
            let accepted = held.withLock { current in
                requests.claim(attempt, during: current.schedule.encoding, for: active.content.cadence).map { claimed in
                    current.clock = draft.clock
                    switch session.isBehind {
                    case true: ()
                    case false: current.schedule.accept(claimed)
                    }
                    return claimed
                }
            }
            accepted.map { claimed in
                let (time, target) = (draft.context.time, draft.tick.presentation)
                active.observePresentation?(draft.tick.drawable, claimed) { presented in
                    SurfacePresentation(state: active.content.state, time: time, target: target, presented: presented, gpu: attempt.gpuDuration)
                }
                switch active.content.program.execution {
                case nil:
                    MainActor.assumeIsolated { active.willPresent(isLatest(claimed)) }
                    draft.tick.drawable.present()
                case .some: draft.tick.present(transactionally: active.configuration.presentsWithTransaction)
                }
            }
            _ = completions.yield(SurfaceCompletion(ticket: submission, ring: ring, session: session, attempt: attempt, encoded: CACurrentMediaTime() - attempt.begun))
        }
        end(attempt)
    }

    @MainActor private func finishOnMain(_ draft: Draft, _ submission: GPUSubmission) { finish(draft, submission) }

    private func end(_ attempt: SurfaceAttempt) {
        let wake = held.withLock { current in current.schedule.end(attempt) ? current.wakeLink : nil }
        wake?()
    }

    // --- [COMPLETION]

    private func complete(_ job: SurfaceCompletion, _ result: Result<GPUCommitMetrics, RenderingError>) {
        requests.recordFaults { faults in
            switch result {
            case .success: faults.complete()
            case .failure(let error): faults.fail(error, of: job.attempt.content)
            }
        }
        switch result {
        case .success(let metrics): job.attempt.spend(.seconds(max(0, metrics.gpuEndTime - metrics.gpuStartTime)))
        case .failure: ()
        }
        let (wake, changed) = held.withLock { current -> ((@Sendable () -> Void)?, Bool) in
            let previous = current.error
            switch result {
            case .failure:
                requests.retry(job.attempt)
                current.schedule.retry(job.attempt)
            case .success(let metrics) where current.schedule.isCurrent(job.attempt):
                current.error = nil
                current.pacing.record(max(metrics.gpuEndTime - metrics.gpuStartTime, job.encoded), at: CACurrentMediaTime())
            case .success: ()
            }
            return (current.schedule.wakesOnCompletion(isContinuous: current.snapshot.isContinuous) ? current.wakeLink : nil, current.error != previous)
        }
        switch result {
        case .failure(let error): record(error, of: job.attempt)
        case .success: ()
        }
        (changed ? statusChanged : nil)?()
        wake?()
    }

    private func fail(_ error: RenderingError, _ attempt: SurfaceAttempt) {
        record(error, of: attempt)
        end(attempt)
    }

    private func record(_ error: RenderingError, of attempt: SurfaceAttempt) {
        let fault = ring.faultedSubmissionID
        let changed = held.withLock { current -> Bool in
            switch error {
            case .cancelled: return false
            case _ where !current.schedule.isCurrent(attempt): return false
            default:
                let changed = current.error != error
                current.error = error
                current.pacing.rest(at: CACurrentMediaTime())
                current.schedule.accept(attempt)
                switch (fault, current.schedule.isRecovering) {
                case (.some, false):
                    requests.recordFaults { faults in faults.recover(from: error) }
                    current.schedule.isRecovering = true
                    current.recovery = Task { [weak self, ring] in
                        let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                        self?.finishRecovery(result, generation: attempt.generation)
                    }
                default: ()
                }
                return changed
            }
        }
        (changed ? statusChanged : nil)?()
    }

    private func finishRecovery(_ result: Result<Void, RenderingError>, generation: UInt64) {
        let wake = held.withLock { current -> (@Sendable () -> Void)? in
            current.recovery = nil
            current.schedule.isRecovering = false
            switch result {
            case _ where current.schedule.isStopped: return nil
            case .success where current.schedule.generation != generation: return current.wakeLink
            case .success:
                current.error = nil
                current.schedule.invalidate()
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
