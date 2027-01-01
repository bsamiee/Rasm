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
    private final class Run: Sendable {
        let link: SurfaceLink
        let ring: FrameRing
        let session: ComputeEffectSession
        let completions: AsyncStream<Completion>.Continuation
        private let drain: Task<Void, Never>

        init(link: SurfaceLink, ring: FrameRing, session: ComputeEffectSession, renderer: SurfaceRenderer) {
            let (stream, continuation) = AsyncStream.makeStream(of: Completion.self)
            (self.link, self.ring, self.session, completions) = (link, ring, session, continuation)
            drain = Task { [weak renderer] in
                await stream.forEach { job in
                    switch job {
                    case .submitted(let ticket, let targets, let attempt, let encoded):
                        do throws(RenderingError) {
                            let metrics = try await ticket.completion()
                            attempt.spend(.seconds(metrics.gpuTime))
                            renderer?.receive(.completed(max(metrics.gpuTime, encoded)), for: attempt, on: link, ring: ring, returning: targets)
                        } catch { renderer?.receive(.failed(error), for: attempt, on: link, ring: ring, returning: Targets()) }
                    case .recover(let attempt):
                        let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                        renderer?.receive(.recovered(result), for: attempt, on: link, ring: ring)
                    }
                }
            }
        }

        deinit { completions.finish() }

        func stop() {
            drain.cancel()
            link.end()
            session.isResident = false
        }
    }

    private struct Targets: Sendable {
        var scene: (any MTLTexture)?
        var enlarged: (any MTLTexture)?
    }

    private struct Draft: Sendable {
        let run: Run
        let targets: Targets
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
        var targets = Targets()
    }

    private enum Completion: Sendable {
        case submitted(GPUSubmission, Targets, SurfaceAttempt, encoded: TimeInterval)
        case recover(SurfaceAttempt)
    }

    private enum Feedback: Sendable {
        case completed(TimeInterval)
        case failed(RenderingError)
        case recovered(Result<Void, RenderingError>)
    }

    private struct Held: Sendable {
        var snapshot: SurfaceSnapshot<State>?
        var demand = SurfaceDemand(.demand)
        var pacing: FramePacing
        var clock = EffectClock()
        var run: Run?
        var playback: SurfaceLink.Playback?
        var error: RenderingError?
        var submission: (attempt: SurfaceAttempt, task: Task<Void, Never>)?
        var rest: (deadline: SuspendingClock.Instant, task: Task<Void, Never>)?
        var expired = 0
        var available: [Targets] = []

        mutating func hasRoom() -> Bool {
            let depth = run?.ring.depth.rawValue ?? 0
            let capacity = demand.cadence == .display ? pacing.framesInFlight(of: depth) : depth
            return depth > 0 && demand.hasRoom(inFlight: depth - available.count, of: capacity)
        }

        func admits(_ presentation: CFTimeInterval, for configuration: MetalSurfaceConfiguration) -> Bool {
            let isPaced: Bool = demand.cadence != .display || pacing.admits(presentation, after: clock.last)
            return rest == nil && isPaced && configuration.admits(presentation, after: clock.last)
        }

        mutating func receive(
            _ feedback: Feedback, for attempt: SurfaceAttempt, returning targets: Targets?, fault: GPUCommitMetrics.ID?, at now: TimeInterval
        ) -> (failure: RenderingError?, recovery: Run?)? {
            switch targets {
            case let targets?: available.append(targets)
            case nil: break
            }
            let current = demand.isCurrent(attempt)
            switch feedback {
            case .recovered(let result):
                demand.isRecovering = false
                switch result {
                case .failure(.cancelled): return nil
                case _ where !current: return nil
                case .success: demand.take(.look)
                case .failure(let failure): demand.faults.refuse(failure)
                }
                error = result.failure
                return (error, nil)
            case _ where !current: return nil
            case .completed(let duration):
                demand.complete(attempt, overrun: duration / pacing.interval)
                pacing.record(duration, at: now)
                return demand.isLatest(attempt) && error.take() != nil ? (nil, nil) : nil
            case .failed(.cancelled):
                demand.reject(attempt, error: .cancelled)
                return nil
            case .failed(let failure):
                switch targets {
                case .some: demand.reject(attempt, error: failure)
                case nil: demand.answer(attempt, isShown: false)
                }
                pacing.rest(at: now)
                error = failure
                switch fault {
                case .some where !demand.isRecovering:
                    demand.faults.recover(from: failure)
                    demand.isRecovering = true
                    return (failure, run)
                default: return (failure, nil)
                }
            }
        }

        mutating func draft(
            _ active: SurfaceSnapshot<State>, on run: Run, revision: UInt64, drawable: any CAMetalDrawable, presentation: CFTimeInterval, deadline: CFTimeInterval, at now: CFTimeInterval
        ) -> Draft? {
            expired = deadline > now ? 0 : expired + 1
            switch expired {
            case pacing.limits.overruns...:
                expired = 0
                pacing.rest(at: now)
                return nil
            case 0: break
            default: return nil
            }
            let (clock, step) = self.clock.showing(at: presentation, isRunning: !active.budget.isPaused)
            let share = active.content.cadence == .demand ? active.configuration.resolution(for: .demand, budget: active.budget, overrun: demand.previewOverrun) : 1
            let context = active.context.with { shown in
                let destination = active.referencePeak == nil ? active.configuration.attachmentColorSpace : active.configuration.pixels.drawableColorSpace.linear
                let timing = EffectContext.FrameTiming(presentationTimestamp: presentation, submissionDeadline: deadline, elapsed: step, nominalInterval: active.interval)
                (shown.time, shown.destination, shown.frameTiming) = ((active.clock ?? clock).time(at: presentation), destination, timing)
            }
            let pixels = active.drawn.surfacePixels(at: share)
            let frame = EffectFrame(bounds: CGRect(origin: .zero, size: active.size), context: context, budget: active.budget, raster: SIMD2(Int(pixels.width), Int(pixels.height)))
            return available.popLast().map { targets in
                Draft(
                    run: run, targets: targets, revision: revision, snapshot: active, drawable: drawable, presentation: presentation, clock: clock, frame: frame, pixels: pixels,
                    attempt: demand.begin(at: now, onStatusChange: active.onStatusChange))
            }
        }
    }

    private let held: Mutex<Held>
    private let events: AsyncStream<SurfaceEvent<State>>.Continuation

    init(pacing: FramePacing.Limits, reportingTo events: AsyncStream<SurfaceEvent<State>>.Continuation) {
        held = Mutex(Held(pacing: FramePacing(limits: pacing)))
        self.events = events
        super.init()
    }

    var pacing: FramePacing { held.withLock(\.pacing) }
    var generation: UInt64 { held.withLock(\.demand.generation) }
    var isRunning: Bool { held.withLock { $0.run != nil } }
    var isRecovering: Bool { held.withLock(\.demand.isRecovering) }
    var error: RenderingError? { held.withLock { current in current.demand.faults.refusal ?? current.error } }
    var awaitsFrame: Bool { held.withLock { current in current.snapshot != nil && (current.demand.awaitsFrame || current.demand.awaitsPresentation) } }

    // --- [LIFECYCLE]

    @MainActor func update(_ next: SurfaceSnapshot<State>, _ change: SurfaceDemand.Change, on layer: CAMetalLayer, resources: (ring: FrameRing, session: ComputeEffectSession)) {
        let (active, previous) = held.withLock { ($0.run, $0.snapshot) }
        defer { extendLifetime(previous) }
        let changes = next.change(after: previous, change)
        let run = active ?? Run(link: SurfaceLink(to: layer, on: next.content.program.execution, for: self), ring: resources.ring, session: resources.session, renderer: self)
        run.session.isResident = next.cadence == .display
        let displaced = held.withLock { current -> Task<Void, Never>? in
            let generation = current.demand.generation
            current.pacing.target(next.interval, limits: next.configuration.pacing)
            current.demand.faults.limits = current.pacing.limits
            current.demand.follow(next.cadence)
            current.demand.take(changes)
            let changed = generation != current.demand.generation
            current.expired = changed ? 0 : current.expired
            current.error = changed || changes == .value ? nil : current.error
            current.pacing = changed && current.rest != nil ? FramePacing(limits: current.pacing.limits, interval: current.pacing.interval) : current.pacing
            current.clock = next.budget.isPaused ? current.clock.resting() : current.clock
            current.available = active == nil ? Array(repeating: Targets(), count: run.ring.depth.rawValue) : current.available
            (current.run, current.snapshot) = (run, next)
            return changed ? current.submission.take()?.task : nil
        }
        displaced?.cancel()
        play()
    }

    @MainActor func stop(_ change: SurfaceDemand.Change = .unchanged) {
        let retired = held.withLock { current -> Held? in
            current.demand.take(change)
            switch current.run {
            case nil: return nil
            case .some:
                current.demand.reset()
                let pacing = FramePacing(limits: current.pacing.limits, interval: current.pacing.interval)
                let idle = Held(demand: current.demand, pacing: pacing, clock: current.clock.resting())
                return exchange(&current, with: idle)
            }
        }
        retired?.submission?.task.cancel()
        retired?.rest?.task.cancel()
        retired?.run?.stop()
    }

    func settle(_ attempt: SurfaceAttempt, presentedAt time: TimeInterval?) -> Bool {
        let settled = held.withLock { !$0.demand.retry(attempt, presentedAt: time) }
        play()
        return settled
    }

    private func play() {
        let timer = SuspendingClock()
        let now = timer.now
        let (link, cancelled) = held.withLock { current -> (SurfaceLink?, Task<Void, Never>?) in
            let ready = current.hasRoom()
            let deadline = ready ? timer.instant(atUptime: current.pacing.resumes).flatMap { $0 > now ? $0 : nil } : nil
            let cancelled = deadline != current.rest?.deadline ? current.rest.take()?.task : nil
            current.rest =
                current.rest
                ?? deadline.map { instant in
                    let wake = Task<Void, Never> { [weak self] in
                        do { try await timer.sleep(until: instant) } catch { return }
                        self?.play()
                    }
                    return (instant, wake)
                }
            let next = ready && current.rest == nil ? current.snapshot?.playback : nil
            return (exchange(&current.playback, with: next) == next ? nil : current.run?.link, cancelled)
        }
        cancelled?.cancel()
        link?.refresh { [weak self] link in self?.held.withLock { $0.run?.link === link ? $0.playback : nil } }
    }

    // --- [FRAMES]

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) { autoreleasepool { tick(link, update) } }

    private func tick(_ link: CAMetalDisplayLink, _ update: CAMetalDisplayLink.Update) {
        let (drawable, presentation, deadline) = (update.drawable, update.targetPresentationTimestamp, update.targetTimestamp)
        let texture = drawable.texture
        let extent = CGSize(width: texture.width, height: texture.height)
        let (device, format) = (texture.device, texture.pixelFormat)
        let running = held.withLock { current in current.playback == nil ? nil : current.run }
        let revision = running.flatMap { run in run.link.owns(link) && device === run.ring.device ? run.ring.historyRevision : nil }
        let now = CACurrentMediaTime()
        let draft = held.withLock { current -> Draft? in
            switch (running, revision, current.snapshot) {
            case (let run?, let revision?, let active?) where current.run === run && current.playback != nil && active.extent == extent && format == active.configuration.pixels.drawablePixelFormat:
                let eligible = current.hasRoom() && current.admits(presentation, for: active.configuration) && run.link.admits(presentation, timely: deadline > now)
                return eligible ? current.draft(active, on: run, revision: revision, drawable: drawable, presentation: presentation, deadline: deadline, at: now) : nil
            default: return nil
            }
        }
        switch draft {
        case let draft?: draw(draft)
        case nil: play()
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
                case .success(.submitted(let submission)): finish(draft, submission, drawing)
                case .success(.skipped): end(draft, returning: drawing.targets)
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
        let resized = active.extent != draft.pixels
        let format = active.referencePeak == nil ? whole.target.pixelFormat : settings.pixels.pixelFormat(for: .working)
        let size = MTLSize(width: Int(draft.pixels.width), height: Int(draft.pixels.height), depth: 1)
        let scene = try resized || active.referencePeak != nil ? whole.texture(reusing: draft.targets.scene, size: size, format: format) : nil
        let frame = scene.map { renderer.frame(for: $0, at: time, on: ring) } ?? whole
        let drawing = SurfaceDrawing(drawable: draft.drawable, target: frame.target, state: active.content.state, frame: draft.frame, session: draft.run.session, label: settings.label)
        let drawn = try active.content.program.make(frame, drawing)
        switch (settings.emptyFrame, scene) {
        case (.skip, _) where drawn.isEmpty: return nil
        case (.clear, _) where drawn.isEmpty: return Built(renderer: renderer, passes: [.render(into: whole.target, load: .clear, label: "Clear drawable")], clears: true)
        case (_, nil): return Built(renderer: renderer, passes: drawn, clears: false)
        case (_, let scene?):
            let spatial = resized && settings.upscaling == .spatial
            let full = try spatial && active.referencePeak != nil ? whole.texture(reusing: draft.targets.enlarged, size: whole.size, format: format) : nil
            let present = ImagePresentation(blend: .disabled)
            let source = shading_color_pixel(space: draft.frame.context.destination)
            let destination = shading_color_pixel(space: settings.pixels.drawableColorSpace)
            let mapping = active.referencePeak.map { ImagePresentation.ColorMapping(from: source, to: destination, highlights: .clip(peakHeadroom: $0)) }
            let scale = spatial ? full ?? whole.target : nil
            let upscale: [Pass] = scale.map { [.upscale(scene, to: $0, mode: settings.pixels.upscaling)] } ?? []
            let output = try spatial && full == nil ? [] : present.passes(full ?? scene, into: whole.target, color: mapping)
            return Built(renderer: renderer, passes: drawn + upscale + output, clears: false, targets: Targets(scene: scene, enlarged: full))
        }
    }

    private func allow(_ draft: Draft) throws(RenderingError) {
        let ring = draft.run.ring
        try RenderingError.require(!Task.isCancelled && held.withLock { $0.demand.allows(draft.attempt) }, .cancelled)
        try ring.faultedSubmissionID.map(RenderingError.ringFaulted)?.raise()
        try RenderingError.require(ring.historyRevision == draft.revision, .cancelled)
    }

    private func submit(_ draft: Draft, holding drawing: Built? = nil) {
        let isOnMain: Bool = draft.snapshot.content.program.execution == nil
        let task = isOnMain ? Task<Void, Never> { @MainActor [weak self] in await self?.send(draft, holding: drawing) } : Task<Void, Never> { [weak self] in await self?.send(draft, holding: drawing) }
        held.withLock { current in current.demand.allows(draft.attempt) ? exchange(&current.submission, with: (draft.attempt, task))?.task : task }?.cancel()
        play()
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
                finish(draft, submission, drawing)
            }
        } catch { fail(error, draft) }
    }

    // --- [ENDINGS]

    private func finish(_ draft: Draft, _ submission: GPUSubmission, _ drawing: Built) {
        let (session, attempt) = (draft.run.session, draft.attempt)
        let requested = held.withLock { $0.demand.isLatest(attempt) } && session.takeFrameRequest()
        let complete = !requested && !session.isBehind && draft.pixels == draft.snapshot.drawn
        let shown = held.withLock { current in
            let accepts = !Task.isCancelled && current.demand.answer(attempt, isShown: true, isFinished: complete)
            current.clock = accepts ? draft.clock : current.clock
            return accepts
        }
        draft.run.completions.yield(.submitted(submission, drawing.targets, attempt, encoded: CACurrentMediaTime() - attempt.begun))
        switch draft.snapshot.content.program.execution {
        case _ where !shown:
            session.requestFrame(while: requested)
            end(draft)
        case _ where !draft.snapshot.configuration.presentsWithTransaction:
            present(draft, clears: drawing.clears)
            end(draft)
        case nil: MainActor.assumeIsolated { transact(draft, clears: drawing.clears) }
        case .some:
            play()
            events.yield(.transaction { [weak self, clears = drawing.clears] in self?.transact(draft, clears: clears) })
        }
    }

    @MainActor private func transact(_ draft: Draft, clears: Bool) {
        CATransaction.begin()
        let owned = held.withLock { $0.demand.allows(draft.attempt) }
        (owned ? draft.snapshot.lead : nil)?.present()
        present(draft, clears: clears)
        CATransaction.commit()
        end(draft)
    }

    private func present(_ draft: Draft, clears: Bool) {
        let (active, attempt) = (draft.snapshot, draft.attempt)
        let drawable = held.withLock { $0.demand.present(attempt) } ? draft.drawable : nil
        let observes = active.cadence != .display || active.onPresentation != nil || active.lead != nil
        (observes ? drawable : nil)?.addPresentedHandler {
            [events, attempt, state = active.content.state, lead = active.lead, observer = active.onPresentation, device = draft.run.ring.device, frame = draft.frame, target = draft.presentation]
            presented in
            let time = presented.presentedTime
            let shown = SurfacePresentation(state: state, device: device, frame: frame, target: target, presented: time > 0 && time.isFinite ? time : nil)
            events.yield(.presented(shown, drawable: presented.drawableID, attempt: attempt, lead: lead, observer: observer, clears: clears))
        }
        drawable?.present()
    }

    private func skip(_ draft: Draft) {
        let lead = held.withLock { current in
            let accepted = current.demand.answer(draft.attempt, isShown: false)
            current.clock = accepted ? draft.clock : current.clock
            return accepted ? draft.snapshot.lead : nil
        }
        end(draft, returning: draft.targets)
        switch lead {
        case let lead?: events.yield(.skipped(lead, draft.attempt))
        case nil: break
        }
    }

    private func end(_ draft: Draft, returning targets: Targets? = nil) {
        let task = held.withLock { current in
            switch targets {
            case let targets? where current.run === draft.run: current.available.append(targets)
            default: break
            }
            current.demand.end(draft.attempt)
            return current.submission?.attempt === draft.attempt ? current.submission.take()?.task : nil
        }
        extendLifetime(task)
        play()
    }

    private func fail(_ error: RenderingError, _ draft: Draft) {
        receive(.failed(error), for: draft.attempt, on: draft.run.link, ring: draft.run.ring)
        end(draft, returning: Targets())
    }

    // --- [COMPLETION]

    private func receive(_ feedback: Feedback, for attempt: SurfaceAttempt, on link: SurfaceLink, ring: FrameRing, returning targets: Targets? = nil) {
        let now = CACurrentMediaTime()
        let fault: GPUCommitMetrics.ID? =
            switch feedback {
            case .failed: ring.faultedSubmissionID
            case .completed, .recovered: nil
            }
        let update = held.withLock { current in current.run?.link === link ? current.receive(feedback, for: attempt, returning: targets, fault: fault, at: now) : nil }
        switch update {
        case let update?:
            events.yield(.changed(update.failure, attempt, on: ring))
            update.recovery?.completions.yield(.recover(attempt))
        case nil: break
        }
        play()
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
    let interval: TimeInterval
    let extent: CGSize
    let referencePeak: Float?
    let size: CGSize
    let drawn: CGSize
    let onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    let onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?

    var cadence: EffectPass.Cadence { content.cadence.resolved(in: budget) }

    func change(after previous: Self?, _ stated: SurfaceDemand.Change) -> SurfaceDemand.Change {
        let last = previous ?? self
        let isSized: Bool = last.extent != extent || last.drawn != drawn || last.size != size
        let isPlaced: Bool = previous == nil || last.lead?.frame.owner !== lead?.frame.owner
        let isAimed: Bool = isPlaced || last.configuration != configuration || last.referencePeak != referencePeak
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
    case transaction(@MainActor @Sendable () -> Void)
    case changed(RenderingError?, SurfaceAttempt, on: FrameRing)
    case skipped(SurfaceLead, SurfaceAttempt)
    case status(MetalSurfaceStatus, generation: UInt64, observer: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?)
    case presented(SurfacePresentation<State>, drawable: Int, attempt: SurfaceAttempt, lead: SurfaceLead?, observer: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?, clears: Bool)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Frame {
    fileprivate func texture(reusing previous: (any MTLTexture)?, size: MTLSize, format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
        switch previous {
        case let kept? where kept.width == size.width && kept.height == size.height && kept.pixelFormat == format: kept
        default: try texture(size: size, format: format)
        }
    }
}
