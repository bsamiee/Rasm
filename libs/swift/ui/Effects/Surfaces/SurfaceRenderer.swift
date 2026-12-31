internal import Concurrency
internal import Containers
internal import Encoding
internal import Foundation
internal import Imaging
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import ReconstructionLayout
internal import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class SurfaceRenderer<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    private struct Run: Sendable {
        let link: SurfaceLink
        let ring: FrameRing
        let session: ComputeEffectSession
        let targets: [SurfaceTargets]
    }

    private struct Draft: Sendable {
        let run: Run
        let targets: SurfaceTargets
        let revision: UInt64
        let snapshot: SurfaceSnapshot<State>
        let drawable: any CAMetalDrawable
        let presentation: CFTimeInterval
        let clock: EffectClock
        let context: EffectContext
        let pixels: CGSize
        let attempt: SurfaceAttempt

        var frame: EffectFrame {
            var frame = EffectFrame(size: snapshot.size, context: context, budget: snapshot.budget)
            frame.raster = SIMD2(Int(pixels.width), Int(pixels.height))
            return frame
        }
    }

    private struct Built: Sendable {
        let passes: [Pass]
        let clears: Bool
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
        var submission: (attempt: SurfaceAttempt, task: Task<Void, Never>)?
        var recovery: (attempt: SurfaceAttempt, task: Task<Void, Never>)?
        var rest: Task<Void, Never>?
        var expired = 0
        var turn = 0

        mutating func hasRoom() -> Bool {
            let depth = snapshot.configuration.ringDepth.rawValue
            let capacity = demand.cadence == .display ? pacing.framesInFlight(of: depth) : depth
            let inFlight = snapshot.isActive ? run?.ring.inFlightCount : nil
            return inFlight.map { inFlight in demand.hasRoom(inFlight: inFlight, of: capacity) } ?? false
        }

        func admits(_ presentation: CFTimeInterval) -> Bool {
            let isPaced: Bool = demand.cadence != .display || pacing.admits(presentation, after: clock.last)
            return rest == nil && isPaced && snapshot.configuration.admits(presentation, after: clock.last)
        }

        mutating func expire() -> Bool {
            expired += 1
            let isResting = expired >= pacing.limits.overruns
            expired = isResting ? 0 : expired
            return isResting
        }

        mutating func draft(on run: Run, drawable: any CAMetalDrawable, presentation: CFTimeInterval, deadline: CFTimeInterval, at now: CFTimeInterval) -> Draft {
            let (active, (clock, step)) = (snapshot, self.clock.showing(at: presentation, isRunning: !snapshot.budget.isPaused))
            let share = active.content.cadence == .demand ? active.configuration.resolution(for: .demand, budget: active.budget, overrun: demand.previewOverrun) : 1
            let context = active.context.with { shown in
                let destination = active.referencePeak == nil ? active.configuration.attachmentColorSpace : active.configuration.pixels.drawableColorSpace.linear
                let timing = EffectContext.FrameTiming(presentationTimestamp: presentation, submissionDeadline: deadline, elapsed: step, nominalInterval: active.interval)
                (shown.time, shown.destination, shown.frameTiming) = ((active.clock ?? clock).time(at: presentation), destination, timing)
            }
            return Draft(
                run: run, targets: run.targets[turn], revision: run.ring.historyRevision, snapshot: active, drawable: drawable, presentation: presentation, clock: clock, context: context,
                pixels: active.drawn.surfacePixels(at: share), attempt: demand.begin(at: now, onStatusChange: active.onStatusChange))
        }

        mutating func settle(_ attempt: SurfaceAttempt) { submission = submission?.attempt === attempt ? nil : submission }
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
    var generation: UInt64 { held.withLock(\.demand.generation) }
    var isRecovering: Bool { held.withLock(\.demand.isRecovering) }
    var error: RenderingError? { held.withLock { current in current.demand.faults.refusal ?? current.error } }
    var awaitsFrame: Bool { held.withLock { current in current.snapshot.isActive && current.demand.awaitsFrame } }
    private var wantsFrame: Bool { held.withLock { current in current.rest == nil && current.hasRoom() } }

    // --- [LIFECYCLE]

    @MainActor func update(_ next: SurfaceSnapshot<State>, _ change: SurfaceDemand.Change, on mount: (layer: CAMetalLayer, ring: FrameRing, session: ComputeEffectSession)?) {
        let (isStarting, rest, displaced) = held.withLock { current -> (Bool, Task<Void, Never>?, Task<Void, Never>?) in
            let generation = current.demand.generation
            current.demand.follow(next.cadence, isShown: next.extent != nil)
            current.demand.take(next.change(after: current.snapshot, change))
            let previousRest = current.pacing.resumes
            current.pacing.target(next.interval, limits: next.configuration.pacing)
            let isAnother = generation != current.demand.generation || !next.isActive || previousRest != current.pacing.resumes
            current.expired = isAnother ? 0 : current.expired
            current.error = generation == current.demand.generation ? current.error : nil
            current.pacing = isAnother && current.rest != nil ? FramePacing(limits: next.configuration.pacing, interval: next.interval ?? current.pacing.interval) : current.pacing
            current.clock = next.isActive && !next.budget.isPaused ? current.clock : current.clock.resting()
            current.snapshot = next
            return (next.isActive && current.run == nil, isAnother ? current.rest.take() : nil, generation != current.demand.generation ? current.submission.take()?.task : nil)
        }
        rest?.cancel()
        displaced?.cancel()
        let started = mount.flatMap { mount in isStarting ? mount : nil }.map { mount in
            let loop = next.content.program.execution?.renderLoop() ?? .interface
            let link = SurfaceLink(to: mount.layer, on: loop, for: self) { [weak self] in self?.wantsFrame ?? false }
            return Run(link: link, ring: mount.ring, session: mount.session, targets: (0..<next.configuration.ringDepth.rawValue).map { _ in SurfaceTargets() })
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
            (current.clock, current.error, current.expired, current.turn) = (current.clock.resting(), nil, 0, 0)
            current.pacing = FramePacing(limits: current.pacing.limits, interval: current.pacing.interval)
            return (current.run.take(), [current.submission.take()?.task, current.recovery.take()?.task, current.rest.take()])
        }
        tasks.forEach { task in task?.cancel() }
        run?.session.isResident = false
        run?.link.end()
    }

    func retry(_ attempt: SurfaceAttempt) -> Bool {
        let link = held.withLock { current in current.demand.retry(attempt) ? current.run?.link : nil }
        link?.play()
        return link != nil
    }

    // --- [FRAMES]

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) { autoreleasepool { tick(link, update) } }

    private func tick(_ link: CAMetalDisplayLink, _ update: CAMetalDisplayLink.Update) {
        let (drawable, presentation, deadline) = (update.drawable, update.targetPresentationTimestamp, update.targetTimestamp)
        let (extent, now) = (CGSize(width: drawable.texture.width, height: drawable.texture.height), CACurrentMediaTime())
        let draft = held.withLock { current -> Draft? in
            switch current.run {
            case let run? where run.link.owns(link):
                let (active, hasRoom) = (current.snapshot, current.hasRoom())
                let isTimely = deadline > now
                let most = active.content.program.execution?.maxTicksPerTurn ?? .max
                let isEligible = hasRoom && active.extent == extent && current.admits(presentation) && run.link.admits(presentation, most: most, timely: isTimely)
                let isDrawn = isEligible && isTimely
                let rests = isEligible && !isTimely && current.expire()
                current.expired = isDrawn ? 0 : current.expired
                current.rest = rests ? rest(&current.pacing, at: now) : current.rest
                link.isPaused = !hasRoom || current.rest != nil || isDrawn && current.demand.cadence != .display
                return isDrawn ? current.draft(on: run, drawable: drawable, presentation: presentation, deadline: deadline, at: now) : nil
            case .some, nil: return nil
            }
        }
        draft.map(draw)
    }

    private func rest(_ pacing: inout FramePacing, at now: TimeInterval) -> Task<Void, Never>? {
        pacing.rest(at: now)
        let timer = SuspendingClock()
        return timer.instant(atUptime: pacing.resumes).map { deadline in
            Task<Void, Never> { [weak self] in
                let reached = (try? await timer.sleep(until: deadline)) != nil
                let link = self?.held.withLock { current -> SurfaceLink? in
                    let wakes = reached && !Task.isCancelled && current.rest != nil && timer.instant(atUptime: current.pacing.resumes) == deadline
                    current.rest = wakes ? nil : current.rest
                    return wakes && current.demand.wantsFrame ? current.run?.link : nil
                }
                link?.play()
            }
        }
    }

    private func draw(_ draft: Draft) {
        let (active, program) = (draft.snapshot, draft.snapshot.content.program)
        do throws(RenderingError) {
            let renderer = try active.content.renderer.orShared(for: draft.run.ring.device)
            let drawing = try built(draft, by: renderer)
            let sent = Result { () throws(RenderingError) -> Renderer.FrameAttempt? in
                try drawing.passes.isEmpty
                ? nil
                : renderer.trySubmit(drawing.passes, on: draft.run.ring, bundle: program.bundle, drawable: draft.drawable, presentation: .manual, label: active.configuration.label) {
                    () throws(RenderingError) in try allow(draft)
                }
            }
            switch sent {
            case .success(.submitted(let submission)?): finish(draft, submission, clears: drawing.clears)
            case .success(.skipped?): end(draft.attempt)
            case .success(.mustWait?), .failure(.unmet(.preparedPipeline)), .failure(.unmet(.measuredField)): submit(draft, holding: drawing, by: renderer)
            case .success(nil): skip(draft)
            case .failure(let error): fail(error, draft)
            }
        } catch .unmet(.preparedPipeline), .unmet(.measuredField) { submit(draft) } catch { fail(error, draft) }
    }

    private func built(_ draft: Draft, by renderer: Renderer) throws(RenderingError) -> Built {
        let (active, ring, time) = (draft.snapshot, draft.run.ring, draft.context.time)
        let settings = active.configuration
        try allow(draft)
        let whole = renderer.frame(for: draft.drawable.texture, at: time, on: ring)
        let format = active.referencePeak == nil ? nil : settings.pixels.pixelFormat(for: .working)
        let isDirect = active.extent == draft.pixels && format == nil
        let target = try isDirect ? whole.target : draft.targets.texture(.scene, over: draft.pixels, format: format ?? whole.target.pixelFormat, in: whole)
        let drawing = SurfaceDrawing(drawable: draft.drawable, target: target, state: active.content.state, frame: draft.frame, session: draft.run.session, label: settings.label)
        let drawn = try active.content.program.make(renderer.frame(for: target, at: time, on: ring), drawing)
        let cleared: [Pass] = settings.emptyFrame == .clear ? [.render(into: whole.target, load: .clear, label: "Clear drawable")] : []
        return try Built(passes: drawn.isEmpty ? cleared : drawn + presentation(of: target, in: draft, on: whole), clears: drawn.isEmpty)
    }

    private func presentation(of target: any MTLTexture, in draft: Draft, on whole: Frame) throws(RenderingError) -> [Pass] {
        let settings = draft.snapshot.configuration
        let enlarged = draft.snapshot.extent != draft.pixels && settings.upscaling == .spatial
        let present = ImagePresentation(blend: .disabled)
        switch draft.snapshot.referencePeak {
        case nil where target === whole.target: return []
        case nil where enlarged: return [.upscale(target, to: whole.target, mode: settings.pixels.upscaling)]
        case nil: return try present.passes(target, into: whole.target)
        case let peak?:
            let source = shading_color_pixel(space: draft.context.destination)
            let destination = shading_color_pixel(space: settings.pixels.drawableColorSpace)
            let mapping = ImagePresentation.ColorMapping(from: source, to: destination, highlights: .clip(peakHeadroom: peak))
            let full = try enlarged ? draft.targets.texture(.enlarged, over: draft.snapshot.extent ?? draft.pixels, format: target.pixelFormat, in: whole) : target
            let mode = settings.pixels.dynamicRange.isExtended ? settings.pixels.upscaling : .linear
            let scale: [Pass] = enlarged ? [.upscale(target, to: full, mode: mode)] : []
            return try scale + present.passes(full, into: whole.target, color: mapping)
        }
    }

    private func allow(_ draft: Draft) throws(RenderingError) {
        let ring = draft.run.ring
        let isAllowed = held.withLock { current in current.run?.link === draft.run.link && current.demand.allows(draft.attempt) }
        try ring.faultedSubmissionID.map(RenderingError.ringFaulted)?.raise()
        try RenderingError.require(!Task.isCancelled && isAllowed && ring.historyRevision == draft.revision, .cancelled)
    }

    private func submit(_ draft: Draft, holding drawing: Built? = nil, by renderer: Renderer? = nil) {
        let isOnMain: Bool = draft.snapshot.content.program.execution == nil
        let task =
            isOnMain
            ? Task<Void, Never> { @MainActor [weak self] in await self?.send(draft, holding: drawing, by: renderer) }
            : Task<Void, Never> { [weak self] in await self?.send(draft, holding: drawing, by: renderer) }
        held.withLock { current in current.demand.allows(draft.attempt) ? exchange(&current.submission, with: (draft.attempt, task))?.task : task }?.cancel()
    }

    private func send(_ draft: Draft, holding drawing: Built?, by renderer: Renderer?) async {
        let (program, label) = (draft.snapshot.content.program, draft.snapshot.configuration.label)
        let result = await Result { () async throws(RenderingError) -> (submission: GPUSubmission, clears: Bool)? in
            let renderer = try (renderer ?? draft.snapshot.content.renderer).orShared(for: draft.run.ring.device)
            let drawing =
                switch drawing {
                case let drawing?: drawing
                case nil: try await SubmissionWaits.retrying { waits async throws(RenderingError) in try waits.collecting { () throws(RenderingError) in try built(draft, by: renderer) } }
                }
            let submission: GPUSubmission? =
                try await drawing.passes.isEmpty
                ? nil
                : renderer.submit(
                    drawing.passes, on: draft.run.ring, bundle: program.bundle, drawable: draft.drawable, presentation: .manual, label: label,
                    validate: { [self] () throws(RenderingError) in try allow(draft) })
            return submission.map { submission in (submission: submission, clears: drawing.clears) }
        }
        switch result {
        case .success(let sent?): finish(draft, sent.submission, clears: sent.clears)
        case .success(nil): skip(draft)
        case .failure(let error): fail(error, draft)
        }
    }

    // --- [ENDINGS]

    private func finish(_ draft: Draft, _ submission: GPUSubmission, clears: Bool) {
        let (session, attempt) = (draft.run.session, draft.attempt)
        let complete = !session.isBehind && draft.pixels == draft.snapshot.drawn
        let shown = held.withLock { current -> Draft? in
            let isFinished = !(current.demand.isLatest(attempt) && session.takeFrameRequest()) && complete
            let isShown = !Task.isCancelled && current.demand.answer(attempt, isShown: true, isFinished: isFinished)
            current.turn = current.run?.link === draft.run.link ? (current.turn + 1) % draft.run.targets.count : current.turn
            current.clock = isShown ? draft.clock : current.clock
            return isShown ? draft : nil
        }
        switch shown {
        case let shown?: present(shown, clears: clears)
        case nil: break
        }
        completions.yield(Completion(run: draft.run, ticket: submission, attempt: attempt, encoded: CACurrentMediaTime() - attempt.begun))
        end(attempt)
    }

    private func present(_ draft: Draft, clears: Bool) {
        let (active, drawable) = (draft.snapshot, draft.drawable)
        let (frame, target, isTransactional) = (draft.frame, draft.presentation, active.configuration.presentsWithTransaction)
        (active.isObserved ? drawable : nil)?.addPresentedHandler {
            [events, attempt = draft.attempt, state = active.content.state, lead = active.lead, observer = active.onPresentation, device = drawable.texture.device] presented in
            let shown = SurfacePresentation(state: state, device: device, frame: frame, target: target, presented: presented.presentedTime, gpu: nil)
            events.yield(.presented(shown, drawable: presented.drawableID, attempt: attempt, lead: lead, observer: observer, clears: clears))
        }
        switch (isTransactional, active.content.program.execution) {
        case (false, _): drawable.present()
        case (true, nil): MainActor.assumeIsolated { present(draft) }
        case (true, .some): Task { @MainActor [weak self] in self?.present(draft) }
        }
    }

    @MainActor private func present(_ draft: Draft) {
        func owned() -> Draft? {
            held.withLock { current in current.run?.link === draft.run.link && current.demand.isCurrent(draft.attempt) ? draft : nil }
        }
        CATransaction.begin()
        owned()?.snapshot.lead?.present()
        owned()?.drawable.present()
        CATransaction.commit()
    }

    private func skip(_ draft: Draft) {
        held.withLock { current in current.clock = current.demand.answer(draft.attempt, isShown: false) ? draft.clock : current.clock }
        end(draft.attempt)
        switch draft.snapshot.lead {
        case let lead?: events.yield(.skipped(lead, draft.attempt))
        case nil: break
        }
    }

    private func end(_ attempt: SurfaceAttempt) {
        held.withLock { current in
            current.settle(attempt)
            return current.demand.end(attempt) ? current.run?.link : nil
        }?.play()
    }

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
                switch current.run {
                case let run? where run.link === job.run.link && current.demand.isCurrent(job.attempt):
                    let (duration, now) = (max(metrics.gpuTime, job.encoded), CACurrentMediaTime())
                    current.demand.complete(job.attempt, overrun: duration / current.pacing.interval)
                    current.pacing.record(duration, at: now)
                    current.rest = current.pacing.resumes > now && current.rest == nil ? rest(&current.pacing, at: now) : current.rest
                    return current.error.take() != nil
                case .some, nil: return false
                }
            }
            (isMended ? events : nil)?.yield(.changed(nil, job.attempt))
        case .failure(let error): record(error, of: job.attempt, on: job.run.ring, submitted: true)
        }
        held.withLock { current in current.run?.ring === job.run.ring && current.demand.wakesOnCompletion ? current.run?.link : nil }?.play()
    }

    private func record(_ error: RenderingError, of attempt: SurfaceAttempt, on ring: FrameRing, submitted: Bool = false) {
        let isFaulted = ring.faultedSubmissionID != nil
        held.withLock { current in
            switch error {
            case .cancelled: break
            case _ where current.run?.ring !== ring || !current.demand.isCurrent(attempt): break
            default:
                let isChanged = current.error != error
                let recovers = isFaulted && !current.demand.isRecovering
                current.error = error
                current.rest = current.rest ?? rest(&current.pacing, at: CACurrentMediaTime())
                switch current.demand.encoding {
                case let encoding? where encoding === attempt: current.demand.answer(attempt, isShown: false)
                case _ where submitted:
                    current.demand.faults.fail(error, of: attempt.content)
                    current.demand.retry(attempt)
                case .some, nil: break
                }
                (isChanged ? events : nil)?.yield(.changed(error, attempt))
                switch current.recovery {
                case nil where recovers:
                    current.demand.faults.recover(from: error)
                    current.demand.isRecovering = true
                    current.recovery = (
                        attempt,
                        Task<Void, Never> { [weak self] in
                            let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                            self?.recover(result, of: ring, in: attempt)
                        }
                    )
                case .some, nil: break
                }
            }
        }
    }

    private func recover(_ result: Result<Void, RenderingError>, of ring: FrameRing, in attempt: SurfaceAttempt) {
        let link = held.withLock { current -> SurfaceLink? in
            let isStopped = current.run?.ring !== ring || current.recovery?.attempt !== attempt
            current.recovery = isStopped ? current.recovery : nil
            current.demand.isRecovering = current.recovery != nil
            switch result {
            case _ where isStopped: return nil
            case _ where !current.demand.isCurrent(attempt): break
            case .success:
                current.error = nil
                current.demand.take(.look)
            case .failure(let failure):
                current.demand.faults.refuse(failure)
                current.error = failure
            }
            return current.run?.link
        }
        link.map { link in
            events.yield(.changed(result.failure, attempt))
            link.play()
        }
    }
}

struct SurfaceSnapshot<State: Equatable & Sendable>: Sendable {
    let content: MetalSurfaceContent<State>
    let configuration: MetalSurfaceConfiguration
    let context: EffectContext
    let budget: EffectBudget
    let activity: RenderActivity
    let clock: EffectClock?
    let lead: SurfaceLead?
    let playback: SurfaceLink.Playback
    let interval: TimeInterval?
    let extent: CGSize?
    let referencePeak: Float?
    let size: CGSize
    let drawn: CGSize
    let layer: UInt64
    let onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    let onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?

    var isObserved: Bool { cadence != .display || onPresentation != nil || lead != nil }
    var cadence: EffectPass.Cadence { content.cadence.resolved(in: budget) }
    var isActive: Bool { extent != nil && content.cadence != .request(nil) }

    func change(after last: Self, _ stated: SurfaceDemand.Change) -> SurfaceDemand.Change {
        let isKept: Bool = last.extent != nil && extent != nil
        let isSized: Bool = isKept && (last.extent != extent || last.drawn != drawn || last.size != size)
        let isPlaced: Bool = last.layer != layer || (last.extent == nil) != (extent == nil) || last.lead?.frame.owner !== lead?.frame.owner
        let isAimed: Bool = isPlaced || last.configuration != configuration || last.cadence != cadence || last.referencePeak != referencePeak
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

@MainActor final class SurfaceLead {
    nonisolated let frame: SurfaceFrame
    private var action: (@MainActor () -> Void)?

    init(_ frame: SurfaceFrame) { (self.frame, action) = (frame, frame.present) }

    func present() { action.take()?() }
}

enum SurfaceEvent<State: Equatable & Sendable>: Sendable {
    case changed(RenderingError?, SurfaceAttempt)
    case skipped(SurfaceLead, SurfaceAttempt)
    case status(MetalSurfaceStatus, generation: UInt64, observer: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?)
    case presented(SurfacePresentation<State>, drawable: Int, attempt: SurfaceAttempt, lead: SurfaceLead?, observer: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?, clears: Bool)
}

private final class SurfaceTargets: Sendable {
    enum Use { case scene, enlarged }

    private let held = Mutex<[Use: any MTLTexture]>([:])

    func texture(_ use: Use, over size: CGSize, format: MTLPixelFormat, in frame: Frame) throws(RenderingError) -> any MTLTexture {
        try held.withLock { held throws(RenderingError) in
            let extent = SIMD2(Int(size.width), Int(size.height))
            let device = frame.target.device
            let texture =
                switch held[use] {
                case let kept? where kept.extent == extent && kept.pixelFormat == format && kept.device === device: kept
                case _ where format == frame.target.pixelFormat: try frame.texture(size: MTLSize(width: extent.x, height: extent.y, depth: 1))
                case .some, nil: try device.texture(.plane(format, over: extent, usage: [.shaderRead, .shaderWrite, .renderTarget]), label: "Effects.MetalSurface.Scene")
                }
            held[use] = texture
            return texture
        }
    }
}
