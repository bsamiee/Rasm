internal import Concurrency
internal import Containers
internal import Foundation
internal import Imaging
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceSnapshot<State: Equatable & Sendable>: Sendable {
    let content: MetalSurfaceContent<State>
    let configuration: MetalSurfaceConfiguration
    let context: EffectContext
    let budget: EffectBudget
    let activity: RenderActivity
    let clock: EffectClock?
    let lead: SurfaceFrame?
    let playback: SurfaceLink.Playback
    let interval: TimeInterval?
    let extent: CGSize?
    let drawn: CGSize
    let layer: UInt64
    let isObserved: Bool

    var cadence: EffectPass.Cadence { content.cadence.resolved(in: budget) }
    var isActive: Bool { extent != nil && content.cadence != .request(nil) }

    func change(after last: Self, _ stated: SurfaceDemand.Change) -> SurfaceDemand.Change {
        let isKept: Bool = last.extent != nil && extent != nil
        let isSized: Bool = isKept && (last.extent != extent || last.drawn != drawn)
        let isPlaced: Bool = last.layer != layer || (last.extent == nil) != (extent == nil)
        let isAimed: Bool = isPlaced || last.configuration != configuration || last.cadence != cadence
        let isSeen: Bool = last.context.still != context.still || last.budget != budget || last.activity != activity || last.clock != clock
        return switch (stated, isSized, isAimed) {
        case (.program, _, _): .program
        case (_, true, _), (.value, _, true): .size
        case (_, false, true): .target
        case (.unchanged, false, false): isSeen ? .look : .unchanged
        case (.look, _, _), (.value, _, _), (.target, _, _), (.size, _, _): stated
        }
    }
}

enum SurfaceEvent<State: Equatable & Sendable>: Sendable {
    case changed
    case cleared
    case status(MetalSurfaceStatus)
    case presented(SurfacePresentation<State>, drawable: Int, attempt: SurfaceAttempt, lead: SurfaceFrame?, layer: UInt64)
}

final class SurfaceRenderer<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    private enum Target { case scene }

    private struct Run: Sendable {
        let link: SurfaceLink
        let ring: FrameRing
        let session: ComputeEffectSession
    }

    private struct Draft: Sendable {
        let run: Run
        let snapshot: SurfaceSnapshot<State>
        let drawable: any CAMetalDrawable
        let presentation: CFTimeInterval
        let clock: EffectClock
        let context: EffectContext
        let pixels: CGSize
        let attempt: SurfaceAttempt
    }

    private struct Completion: Sendable {
        let run: Run
        let ticket: GPUSubmission
        let attempt: SurfaceAttempt
        let encoded: TimeInterval
    }

    private struct Held: Sendable {
        var snapshot: SurfaceSnapshot<State>
        var demand: SurfaceDemand
        var pacing: FramePacing
        var clock = EffectClock()
        var run: Run?
        var error: RenderingError?
        var submission: Task<Void, Never>?
        var recovery: Task<Void, Never>?

        mutating func hasRoom() -> Bool {
            let depth = snapshot.configuration.ringDepth.rawValue
            let capacity = demand.cadence == .display ? pacing.framesInFlight(of: depth) : depth
            let inFlight = snapshot.isActive ? run?.ring.inFlightCount : nil
            return inFlight.map { inFlight in demand.hasRoom(inFlight: inFlight, of: capacity) } ?? false
        }

        func admits(_ presentation: CFTimeInterval) -> Bool {
            let isPaced: Bool = demand.cadence != .display || pacing.admits(presentation, after: clock.last)
            return isPaced && snapshot.configuration.admits(presentation, after: clock.last)
        }

        func lead(of attempt: SurfaceAttempt, drawnBeside lead: SurfaceFrame?) -> SurfaceFrame? { demand.isLatest(attempt) ? snapshot.lead : lead }
    }

    private let held: Mutex<Held>
    private let events: AsyncStream<SurfaceEvent<State>>.Continuation
    private let completions: AsyncStream<Completion>.Continuation

    init(_ snapshot: SurfaceSnapshot<State>, reportingTo events: AsyncStream<SurfaceEvent<State>>.Continuation) {
        let pacing = FramePacing(limits: snapshot.configuration.pacing)
        let (stream, continuation) = AsyncStream.makeStream(of: Completion.self)
        held = Mutex(Held(snapshot: snapshot, demand: SurfaceDemand(snapshot.cadence), pacing: pacing))
        (self.events, completions) = (events, continuation)
        super.init()
        _ = Task<Void, Never> { [weak self] in
            await stream.forEach { job in
                let result = await Result { () async throws(RenderingError) in try await job.ticket.completion() }
                self?.complete(job, result)
            }
        }
    }

    deinit { completions.finish() }

    var pacing: FramePacing { held.withLock(\.pacing) }
    var isRecovering: Bool { held.withLock(\.demand.isRecovering) }
    var error: RenderingError? { held.withLock { current in current.demand.faults.refusal ?? current.error } }
    var awaitsFrame: Bool { held.withLock { current in current.snapshot.isActive && current.demand.awaitsFrame } }
    private var wantsFrame: Bool { held.withLock { current in current.hasRoom() } }

    // --- [LIFECYCLE]

    @MainActor func update(_ next: SurfaceSnapshot<State>, _ change: SurfaceDemand.Change, on mount: (layer: CAMetalLayer, ring: FrameRing, session: ComputeEffectSession)?) {
        let isStarting = held.withLock { current -> Bool in
            current.demand.follow(next.cadence, isShown: next.extent != nil)
            current.demand.take(next.change(after: current.snapshot, change))
            current.pacing.target(next.interval, limits: next.configuration.pacing)
            current.clock = next.isActive && !next.budget.isPaused ? current.clock : current.clock.resting()
            current.snapshot = next
            return next.isActive && current.run == nil
        }
        let started = (isStarting ? mount : nil).map { mount in
            let loop = next.content.program.execution?.renderLoop() ?? .interface
            let link = SurfaceLink(to: mount.layer, on: loop, for: self) { [weak self] in self?.wantsFrame ?? false }
            return Run(link: link, ring: mount.ring, session: mount.session)
        }
        let run = held.withLock { current -> Run? in
            current.run = started ?? current.run
            return current.run
        }
        run?.session.isResident = next.isActive && next.cadence == .display
        run?.link.play(next.playback)
    }

    func stop() {
        let (run, tasks) = held.withLock { current -> (Run?, [Task<Void, Never>?]) in
            current.demand.reset()
            (current.clock, current.error) = (current.clock.resting(), nil)
            return (current.run.take(), [current.submission.take(), current.recovery.take()])
        }
        tasks.forEach { task in task?.cancel() }
        run?.session.isResident = false
        run?.link.end()
        run?.link.loop.turns?.leave(ObjectIdentifier(self))
    }

    func retry(_ attempt: SurfaceAttempt) -> Bool {
        let link = held.withLock { current in current.demand.retry(attempt) ? current.run?.link : nil }
        link?.wake()
        return link != nil
    }

    func lead(of attempt: SurfaceAttempt, drawnBeside lead: SurfaceFrame?) -> SurfaceFrame? { held.withLock { current in current.lead(of: attempt, drawnBeside: lead) } }

    // --- [FRAMES]

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let (drawable, presentation, deadline) = (update.drawable, update.targetPresentationTimestamp, update.targetTimestamp)
        let extent = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let draft = held.withLock { current -> Draft? in
            let (active, hasRoom) = (current.snapshot, current.hasRoom())
            let most = active.content.program.execution?.maxTicksPerTurn ?? .max
            let isTimely = deadline > CACurrentMediaTime() && active.extent == extent && current.admits(presentation)
            let run = (hasRoom && isTimely ? current.run : nil).flatMap { run in run.link.loop.turns?.admit(ObjectIdentifier(self), at: presentation, most: most) == false ? nil : run }
            link.isPaused = !hasRoom || run != nil && current.demand.cadence != .display
            let (clock, step) = current.clock.showing(at: presentation, isRunning: !active.budget.isPaused)
            let timing = EffectContext.FrameTiming(presentationTimestamp: presentation, submissionDeadline: deadline, elapsed: step, nominalInterval: active.interval)
            return run.map { run in
                let share = active.content.cadence == .demand ? active.configuration.resolution(for: .demand, budget: active.budget, overrun: current.demand.previewOverrun) : 1
                let pixels = active.drawn.surfacePixels(at: share)
                let context = active.context.with { shown in
                    (shown.time, shown.destination, shown.frameTiming) = ((active.clock ?? clock).time(at: presentation), active.configuration.attachmentColorSpace, timing)
                    shown.pixelLength = pixels == active.drawn ? active.context.pixelLength : active.context.pixelLength * active.drawn.width / pixels.width
                }
                return Draft(
                    run: run, snapshot: active, drawable: drawable, presentation: presentation, clock: clock, context: context, pixels: pixels, attempt: current.demand.begin(at: CACurrentMediaTime()))
            }
        }
        draft.map(draw)
    }

    private func draw(_ draft: Draft) {
        let (active, ring, time) = (draft.snapshot, draft.run.ring, draft.context.time)
        let (settings, program) = (active.configuration, active.content.program)
        do throws(RenderingError) {
            let renderer = try Renderer.shared(for: ring.device)
            let whole = renderer.frame(for: draft.drawable.texture, at: time, on: ring)
            let size = MTLSize(width: Int(draft.pixels.width), height: Int(draft.pixels.height), depth: 1)
            let target = active.extent == draft.pixels ? whole.target : try whole.history(Target.scene, size: size)
            let frame = EffectFrame(size: draft.context.size(of: target), context: draft.context, budget: active.budget)
            let drawing = SurfaceDrawing(drawable: draft.drawable, target: target, state: active.content.state, frame: frame, session: draft.run.session, label: settings.label)
            let drawn = try program.make(renderer.frame(for: target, at: time, on: ring), drawing)
            let enlarged: [Pass] =
                switch settings.upscaling {
                case _ where target === whole.target || drawn.isEmpty: []
                case .spatial: [.upscale(target, to: whole.target, mode: settings.pixels.upscaling)]
                case .compositor: try ImagePresentation(blend: .disabled).passes(target, into: whole.target)
                }
            let cleared = settings.emptyFrame == .clear ? [Pass.render(into: whole.target, load: .clear, label: "Clear drawable")] : []
            let passes = drawn.isEmpty ? cleared : drawn + enlarged
            let sent: Renderer.FrameAttempt? =
                try passes.isEmpty
                ? nil
                : renderer.trySubmit(passes, on: ring, bundle: program.bundle, drawable: draft.drawable, presentation: .manual, label: settings.label) { () throws(RenderingError) in
                    try allow(draft.attempt)
                }
            switch sent {
            case .submitted(let submission)?: finish(draft, submission)
            case .skipped?: end(draft.attempt)
            case .mustWait?: submit(passes, of: draft, by: renderer)
            case nil: skip(draft)
            }
        } catch .unmet(.preparedPipeline), .unmet(.measuredField) { end(draft.attempt) } catch { fail(error, draft) }
    }

    private func allow(_ attempt: SurfaceAttempt) throws(RenderingError) {
        switch !Task.isCancelled && held.withLock({ current in current.demand.allows(attempt) }) {
        case true: ()
        case false: throw .cancelled
        }
    }

    private func submit(_ passes: [Pass], of draft: Draft, by renderer: Renderer) {
        let isOnMain: Bool = draft.snapshot.content.program.execution == nil
        let task =
            isOnMain
            ? Task<Void, Never> { @MainActor [weak self] in await self?.send(passes, of: draft, by: renderer) } : Task<Void, Never> { [weak self] in await self?.send(passes, of: draft, by: renderer) }
        held.withLock { current in exchange(&current.submission, with: task) }?.cancel()
    }

    private func send(_ passes: [Pass], of draft: Draft, by renderer: Renderer) async {
        let (program, label) = (draft.snapshot.content.program, draft.snapshot.configuration.label)
        let result = await Result { () async throws(RenderingError) in
            try await renderer.submit(
                passes, on: draft.run.ring, bundle: program.bundle, drawable: draft.drawable, presentation: .manual, label: label,
                validate: { [self] () throws(RenderingError) in try allow(draft.attempt) })
        }
        switch result {
        case .success(let submission): finish(draft, submission)
        case .failure(let error): fail(error, draft)
        }
    }

    // --- [ENDINGS]

    private func finish(_ draft: Draft, _ submission: GPUSubmission) {
        let (session, attempt) = (draft.run.session, draft.attempt)
        let isFinished = !session.takeFrameRequest() && !session.isBehind && draft.pixels == draft.snapshot.drawn
        let (isShown, lead) = held.withLock { current -> (Bool, SurfaceFrame?) in
            let isShown = !Task.isCancelled && current.demand.answer(attempt, isShown: true, isFinished: isFinished)
            current.clock = isShown ? draft.clock : current.clock
            return (isShown, current.lead(of: attempt, drawnBeside: draft.snapshot.lead))
        }
        (isShown ? present : nil)?(draft, lead)
        _ = completions.yield(Completion(run: draft.run, ticket: submission, attempt: attempt, encoded: CACurrentMediaTime() - attempt.begun))
        end(attempt)
    }

    private func present(_ draft: Draft, beside lead: SurfaceFrame?) {
        let (active, drawable) = (draft.snapshot, draft.drawable)
        let (time, target) = (draft.context.time, draft.presentation)
        (active.isObserved ? drawable : nil)?.addPresentedHandler { [events, attempt = draft.attempt] presented in
            let shown = SurfacePresentation(state: active.content.state, time: time, target: target, presented: presented.presentedTime, gpu: nil)
            _ = events.yield(.presented(shown, drawable: presented.drawableID, attempt: attempt, lead: active.lead, layer: active.layer))
        }
        switch (active.content.program.execution, active.configuration.presentsWithTransaction) {
        case (nil, _):
            MainActor.assumeIsolated { lead?.present() }
            drawable.present()
        case (.some, false): drawable.present()
        case (.some, true):
            CATransaction.begin()
            drawable.present()
            CATransaction.commit()
        }
    }

    private func skip(_ draft: Draft) {
        let lead = held.withLock { current -> SurfaceFrame? in
            current.clock = current.demand.answer(draft.attempt, isShown: false) ? draft.clock : current.clock
            return current.lead(of: draft.attempt, drawnBeside: draft.snapshot.lead)
        }
        end(draft.attempt)
        _ = lead.map { lead in Task<Void, Never> { @MainActor in lead.present() } }
    }

    private func end(_ attempt: SurfaceAttempt) { held.withLock { current in current.demand.end(attempt) ? current.run?.link : nil }?.wake() }

    private func fail(_ error: RenderingError, _ draft: Draft) {
        record(error, of: draft.attempt, on: draft.run.ring)
        end(draft.attempt)
    }

    // --- [COMPLETION]

    private func complete(_ job: Completion, _ result: Result<GPUCommitMetrics, RenderingError>) {
        switch result {
        case .success(let metrics):
            job.attempt.spend(.seconds(max(0, metrics.gpuTime)))
            let isMended = held.withLock { current -> Bool in
                let duration = max(metrics.gpuTime, job.encoded)
                current.demand.complete(job.attempt, overrun: duration / current.pacing.interval)
                let isCurrent = current.demand.isCurrent(job.attempt)
                var pacing = current.pacing
                pacing.record(duration, at: CACurrentMediaTime())
                let isMended = isCurrent && current.error != nil
                (current.pacing, current.error) = isCurrent ? (pacing, nil) : (current.pacing, current.error)
                return isMended
            }
            _ = (isMended ? events : nil)?.yield(.changed)
        case .failure(let error):
            held.withLock { current in
                current.demand.faults.fail(error, of: job.attempt.content)
                _ = current.demand.retry(job.attempt)
            }
            record(error, of: job.attempt, on: job.run.ring)
        }
        held.withLock { current in current.demand.wakesOnCompletion ? current.run?.link : nil }?.wake()
    }

    private func record(_ error: RenderingError, of attempt: SurfaceAttempt, on ring: FrameRing) {
        let isFaulted = ring.faultedSubmissionID != nil
        let isChanged = held.withLock { current -> Bool in
            switch error {
            case .cancelled: return false
            case _ where !current.demand.isCurrent(attempt): return false
            default:
                let isChanged = current.error != error
                let recovers = isFaulted && !current.demand.isRecovering
                current.error = error
                current.pacing.rest(at: CACurrentMediaTime())
                _ = current.demand.answer(attempt, isShown: false)
                (recovers ? error : nil).map { error in
                    current.demand.faults.recover(from: error)
                    current.demand.isRecovering = true
                    current.recovery = Task<Void, Never> { [weak self] in
                        let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                        self?.recover(result, in: attempt.generation)
                    }
                }
                return isChanged
            }
        }
        _ = (isChanged ? events : nil)?.yield(.changed)
    }

    private func recover(_ result: Result<Void, RenderingError>, in generation: UInt64) {
        let link = held.withLock { current -> SurfaceLink? in
            let isStopped = current.recovery.take() == nil
            current.demand.isRecovering = current.demand.isRecovering && isStopped
            switch result {
            case _ where isStopped: return nil
            case .success where current.demand.generation != generation: ()
            case .success:
                current.error = nil
                current.demand.take(.look)
            case .failure(let failure):
                current.demand.faults.refuse(failure)
                current.error = failure
            }
            return current.run?.link
        }
        _ = events.yield(.changed)
        link?.wake()
    }
}
