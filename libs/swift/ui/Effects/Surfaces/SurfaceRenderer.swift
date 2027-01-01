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
        let frame: EffectFrame
        let pixels: CGSize
        let attempt: SurfaceAttempt
    }

    private struct Built: Sendable {
        let renderer: Renderer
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
        var snapshot: SurfaceSnapshot<State>?
        var demand = SurfaceDemand(.demand)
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
            switch run {
            case let run? where snapshot != nil:
                let depth = run.ring.depth.rawValue
                let capacity = demand.cadence == .display ? pacing.framesInFlight(of: depth) : depth
                return demand.hasRoom(inFlight: run.ring.inFlightCount, of: capacity)
            case .some, nil: return false
            }
        }

        func admits(_ presentation: CFTimeInterval, for configuration: MetalSurfaceConfiguration) -> Bool {
            let isPaced: Bool = demand.cadence != .display || pacing.admits(presentation, after: clock.last)
            return rest == nil && isPaced && configuration.admits(presentation, after: clock.last)
        }

        mutating func expire() -> Bool {
            expired += 1
            let isResting = expired >= pacing.limits.overruns
            expired = isResting ? 0 : expired
            return isResting
        }

        mutating func draft(_ active: SurfaceSnapshot<State>, on run: Run, drawable: any CAMetalDrawable, presentation: CFTimeInterval, deadline: CFTimeInterval, at now: CFTimeInterval) -> Draft {
            let (clock, step) = self.clock.showing(at: presentation, isRunning: !active.budget.isPaused)
            let share = active.content.cadence == .demand ? active.configuration.resolution(for: .demand, budget: active.budget, overrun: demand.previewOverrun) : 1
            let context = active.context.with { shown in
                let destination = active.referencePeak == nil ? active.configuration.attachmentColorSpace : active.configuration.pixels.drawableColorSpace.linear
                let timing = EffectContext.FrameTiming(presentationTimestamp: presentation, submissionDeadline: deadline, elapsed: step, nominalInterval: active.interval)
                (shown.time, shown.destination, shown.frameTiming) = ((active.clock ?? clock).time(at: presentation), destination, timing)
            }
            let pixels = active.drawn.surfacePixels(at: share)
            let frame = EffectFrame(bounds: CGRect(origin: .zero, size: active.size), context: context, budget: active.budget, raster: SIMD2(Int(pixels.width), Int(pixels.height)))
            return Draft(
                run: run, targets: run.targets[turn], revision: run.ring.historyRevision, snapshot: active, drawable: drawable, presentation: presentation, clock: clock, frame: frame, pixels: pixels,
                attempt: demand.begin(at: now, onStatusChange: active.onStatusChange))
        }
    }

    private let held: Mutex<Held>
    private let events: AsyncStream<SurfaceEvent<State>>.Continuation
    private let completions: AsyncStream<Completion>.Continuation

    init(pacing: FramePacing.Limits, reportingTo events: AsyncStream<SurfaceEvent<State>>.Continuation) {
        let (stream, continuation) = AsyncStream.makeStream(of: Completion.self)
        held = Mutex(Held(pacing: FramePacing(limits: pacing)))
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
    var awaitsFrame: Bool { held.withLock { current in current.snapshot != nil && current.demand.awaitsFrame } }
    private var wantsFrame: Bool { held.withLock { current in current.rest == nil && current.hasRoom() } }

    // --- [LIFECYCLE]

    @MainActor func update(_ next: SurfaceSnapshot<State>, _ change: SurfaceDemand.Change, on layer: CAMetalLayer?, resources: (ring: FrameRing, session: ComputeEffectSession)?) {
        let (running, rest, displaced) = held.withLock { current -> (Run?, Task<Void, Never>?, Task<Void, Never>?) in
            let generation = current.demand.generation
            let previousRest = current.pacing.resumes
            current.pacing.target(next.interval, limits: next.configuration.pacing)
            current.demand.faults.limits = current.pacing.limits
            current.demand.follow(next.cadence, isShown: next.extent != nil)
            current.demand.take(next.change(after: current.snapshot, change))
            let isAnother = generation != current.demand.generation || !next.isActive || previousRest != current.pacing.resumes
            current.expired = isAnother ? 0 : current.expired
            current.error = generation == current.demand.generation ? current.error : nil
            current.pacing = isAnother && current.rest != nil ? FramePacing(limits: next.configuration.pacing, interval: next.interval ?? current.pacing.interval) : current.pacing
            current.clock = next.isActive && !next.budget.isPaused ? current.clock : current.clock.resting()
            current.snapshot = next.isActive ? next : nil
            return (current.run, isAnother ? current.rest.take() : nil, generation != current.demand.generation ? current.submission.take()?.task : nil)
        }
        rest?.cancel()
        displaced?.cancel()
        let run: Run?
        switch (running, layer, resources) {
        case (nil, let layer?, let ready?) where next.isActive:
            let link = SurfaceLink(to: layer, on: next.content.program.execution, for: self) { [weak self] in self?.wantsFrame ?? false }
            run = Run(link: link, ring: ready.ring, session: ready.session, targets: (0..<ready.ring.depth.rawValue).map { _ in SurfaceTargets() })
            held.withLock { $0.run = run }
        default: run = running
        }
        run?.session.isResident = next.isActive && next.cadence == .display
        run?.link.play(next.playback)
    }

    @MainActor func stop() {
        let (run, tasks) = held.withLock { current -> (Run?, [Task<Void, Never>?]) in
            current.demand.reset()
            current.snapshot = nil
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
            switch (current.run, current.snapshot) {
            case (let run?, let active?) where run.link.owns(link):
                let hasRoom = current.hasRoom()
                let isTimely = deadline > now
                let isEligible = hasRoom && active.extent == extent && current.admits(presentation, for: active.configuration) && run.link.admits(presentation, timely: isTimely)
                let isDrawn = isEligible && isTimely
                let rests = isEligible && !isTimely && current.expire()
                current.expired = isDrawn ? 0 : current.expired
                current.rest = rests ? rest(&current.pacing, at: now) : current.rest
                link.isPaused = !hasRoom || current.rest != nil || isDrawn && current.demand.cadence != .display
                return isDrawn ? current.draft(active, on: run, drawable: drawable, presentation: presentation, deadline: deadline, at: now) : nil
            default: return nil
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
            switch try built(draft) {
            case nil: skip(draft)
            case let drawing?:
                let sent = Result { () throws(RenderingError) in
                    try drawing.renderer.trySubmit(drawing.passes, on: draft.run.ring, bundle: program.bundle, drawable: draft.drawable, presentation: .manual, label: active.configuration.label) {
                        () throws(RenderingError) in try allow(draft)
                    }
                }
                switch sent {
                case .success(.submitted(let submission)): finish(draft, submission, clears: drawing.clears)
                case .success(.skipped): end(draft.attempt)
                case .success(.mustWait), .failure(.unmet(.preparedPipeline)), .failure(.unmet(.measuredField)): submit(draft, holding: drawing)
                case .failure(let error): fail(error, draft)
                }
            }
        } catch .unmet(.preparedPipeline), .unmet(.measuredField) { submit(draft) } catch { fail(error, draft) }
    }

    private func built(_ draft: Draft) throws(RenderingError) -> Built? {
        let (active, ring, time) = (draft.snapshot, draft.run.ring, draft.frame.context.time)
        let settings = active.configuration
        try allow(draft)
        let renderer = try active.content.renderer.orShared(for: ring.device)
        let whole = renderer.frame(for: draft.drawable.texture, at: time, on: ring)
        let format = active.referencePeak == nil ? nil : settings.pixels.pixelFormat(for: .working)
        let isDirect = active.extent == draft.pixels && format == nil
        let target = try isDirect ? whole.target : draft.targets.texture(.scene, over: draft.pixels, format: format ?? whole.target.pixelFormat, in: whole)
        let drawing = SurfaceDrawing(drawable: draft.drawable, target: target, state: active.content.state, frame: draft.frame, session: draft.run.session, label: settings.label)
        let frame = isDirect ? whole : renderer.frame(for: target, at: time, on: ring)
        let drawn = try active.content.program.make(frame, drawing)
        return switch settings.emptyFrame {
        case .skip where drawn.isEmpty: nil
        case .clear where drawn.isEmpty: Built(renderer: renderer, passes: [.render(into: whole.target, load: .clear, label: "Clear drawable")], clears: true)
        case .skip, .clear: try Built(renderer: renderer, passes: isDirect ? drawn : drawn + presentation(of: target, in: draft, on: whole), clears: false)
        }
    }

    private func presentation(of target: any MTLTexture, in draft: Draft, on whole: Frame) throws(RenderingError) -> [Pass] {
        let settings = draft.snapshot.configuration
        let enlarged = draft.snapshot.extent != draft.pixels && settings.upscaling == .spatial
        let present = ImagePresentation(blend: .disabled)
        switch draft.snapshot.referencePeak {
        case nil where enlarged: return [.upscale(target, to: whole.target, mode: settings.pixels.upscaling)]
        case nil: return try present.passes(target, into: whole.target)
        case let peak?:
            let source = shading_color_pixel(space: draft.frame.context.destination)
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

    private func submit(_ draft: Draft, holding drawing: Built? = nil) {
        let isOnMain: Bool = draft.snapshot.content.program.execution == nil
        let task = isOnMain ? Task<Void, Never> { @MainActor [weak self] in await self?.send(draft, holding: drawing) } : Task<Void, Never> { [weak self] in await self?.send(draft, holding: drawing) }
        held.withLock { current in current.demand.allows(draft.attempt) ? exchange(&current.submission, with: (draft.attempt, task))?.task : task }?.cancel()
    }

    private func send(_ draft: Draft, holding drawing: Built?) async {
        let (program, label) = (draft.snapshot.content.program, draft.snapshot.configuration.label)
        do throws(RenderingError) {
            let drawing: Built? =
                switch drawing {
                case let drawing?: drawing
                case nil: try await SubmissionWaits.retrying { waits async throws(RenderingError) in try waits.collecting { () throws(RenderingError) in try built(draft) } }
                }
            switch drawing {
            case nil: skip(draft)
            case let drawing?:
                let submission = try await drawing.renderer.submit(
                    drawing.passes, on: draft.run.ring, bundle: program.bundle, drawable: draft.drawable, presentation: .manual, label: label,
                    validate: { [self] () throws(RenderingError) in try allow(draft) })
                finish(draft, submission, clears: drawing.clears)
            }
        } catch { fail(error, draft) }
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
        switch active.cadence {
        case .display where active.onPresentation == nil && active.lead == nil: break
        case .display, .request, .demand:
            drawable.addPresentedHandler {
                [events, attempt = draft.attempt, state = active.content.state, lead = active.lead, observer = active.onPresentation, device = drawable.texture.device] presented in
                let time = presented.presentedTime
                let shown = SurfacePresentation(state: state, device: device, frame: frame, target: target, presented: time > 0 && time.isFinite ? time : nil)
                events.yield(.presented(shown, drawable: presented.drawableID, attempt: attempt, lead: lead, observer: observer, clears: clears))
            }
        }
        switch active.content.program.execution {
        case _ where !isTransactional: drawable.present()
        case nil: MainActor.assumeIsolated { present(draft) }
        case .some: Task { @MainActor [weak self] in self?.present(draft) }
        }
    }

    @MainActor private func present(_ draft: Draft) {
        func owned() -> Draft? { held.withLock { current in current.run?.link === draft.run.link && current.demand.isCurrent(draft.attempt) ? draft : nil } }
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
            current.submission = current.submission?.attempt === attempt ? nil : current.submission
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
            let mended = held.withLock { current -> RenderingError? in
                switch current.run {
                case let run? where run.link === job.run.link && current.demand.isCurrent(job.attempt):
                    let (duration, now) = (max(metrics.gpuTime, job.encoded), CACurrentMediaTime())
                    current.demand.complete(job.attempt, overrun: duration / current.pacing.interval)
                    current.pacing.record(duration, at: now)
                    current.rest = current.pacing.resumes > now && current.rest == nil ? rest(&current.pacing, at: now) : current.rest
                    return current.error.take()
                case .some, nil: return nil
                }
            }
            switch mended {
            case .some: events.yield(.changed(nil, job.attempt, on: job.run.ring))
            case nil: break
            }
        case .failure(let error): record(error, of: job.attempt, on: job.run.ring, submitted: true)
        }
        held.withLock { current in current.run?.ring === job.run.ring && current.demand.wakesOnCompletion ? current.run?.link : nil }?.play()
    }

    private func record(_ error: RenderingError, of attempt: SurfaceAttempt, on ring: FrameRing, submitted: Bool = false) {
        let fault = ring.faultedSubmissionID
        held.withLock { current in
            switch error {
            case .cancelled: break
            case _ where current.run?.ring !== ring || !current.demand.isCurrent(attempt): break
            default:
                current.rest = current.rest ?? rest(&current.pacing, at: CACurrentMediaTime())
                switch current.demand.encoding {
                case _ where submitted:
                    current.demand.faults.fail(error, of: attempt.content)
                    current.demand.retry(attempt)
                case let encoding? where encoding === attempt: current.demand.answer(attempt, isShown: false)
                case .some, nil: break
                }
                switch exchange(&current.error, with: error) {
                case let known? where known == error: break
                case .some, nil: events.yield(.changed(error, attempt, on: ring))
                }
                switch (fault, current.recovery) {
                case (.some, nil):
                    current.demand.faults.recover(from: error)
                    current.demand.isRecovering = true
                    let task = Task<Void, Never> { [weak self] in
                        let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                        self?.recover(result, of: ring, in: attempt)
                    }
                    current.recovery = (attempt, task)
                default: break
                }
            }
        }
    }

    private func recover(_ result: Result<Void, RenderingError>, of ring: FrameRing, in attempt: SurfaceAttempt) {
        let link = held.withLock { current -> SurfaceLink? in
            switch current.recovery {
            case let pending? where pending.attempt === attempt && current.run?.ring === ring:
                current.recovery = nil
                current.demand.isRecovering = false
                switch result {
                case _ where !current.demand.isCurrent(attempt): break
                case .success:
                    current.error = nil
                    current.demand.take(.look)
                case .failure(let failure):
                    current.demand.faults.refuse(failure)
                    current.error = failure
                }
                return current.run?.link
            case .some, nil: return nil
            }
        }
        switch link {
        case let active?:
            events.yield(.changed(result.failure, attempt, on: ring))
            active.play()
        case nil: break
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
    let onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    let onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?

    var cadence: EffectPass.Cadence { content.cadence.resolved(in: budget) }
    var isActive: Bool { extent != nil && content.cadence != .request(nil) }

    func change(after previous: Self?, _ stated: SurfaceDemand.Change) -> SurfaceDemand.Change {
        let last = previous ?? self
        let isSized: Bool = isActive && (last.extent != extent || last.drawn != drawn || last.size != size)
        let isPlaced: Bool = isActive != (previous != nil) || last.lead?.frame.owner !== lead?.frame.owner
        let isAimed: Bool = isPlaced || last.configuration != configuration || last.cadence != cadence || last.referencePeak != referencePeak
        let isSeen: Bool = last.context.still != context.still || last.budget != budget || last.activity != activity || last.clock != clock
        return switch stated {
        case .program: .program
        case _ where isSized || stated == .value && isAimed: .size
        case _ where isAimed: .target
        case .unchanged: isSeen ? .look : .unchanged
        case .look, .value, .target, .size: stated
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
    case changed(RenderingError?, SurfaceAttempt, on: FrameRing)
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
