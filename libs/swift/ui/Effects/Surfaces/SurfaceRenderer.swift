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
    let isObserved: Bool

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

final class SurfaceLead: Sendable {
    let frame: SurfaceFrame
    private let isTaken = Atomic(false)

    init(_ frame: SurfaceFrame) { self.frame = frame }

    @MainActor func present() { (isTaken.exchange(true, ordering: .relaxed) ? nil : frame)?.present() }
}

enum SurfaceEvent<State: Equatable & Sendable>: Sendable {
    case changed(RenderingError?)
    case skipped(SurfaceLead)
    case status(MetalSurfaceStatus)
    case presented(SurfacePresentation<State>, drawable: Int, attempt: SurfaceAttempt, lead: SurfaceLead?, layer: UInt64, clears: Bool)
}

private final class SurfaceTargets: Sendable {
    enum Use { case scene, enlarged }

    private let held = Mutex<[Use: any MTLTexture]>([:])

    func texture(_ use: Use, over size: CGSize, format: MTLPixelFormat, beside drawable: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        try held.withLock { held throws(RenderingError) in
            let (width, height) = (Int(size.width), Int(size.height))
            let kept = held[use].flatMap { texture in (texture.width, texture.height, texture.pixelFormat) == (width, height, format) && texture.device === drawable.device ? texture : nil }
            let texture =
                switch kept {
                case let kept?: kept
                case nil: try drawable.device.texture(.plane(format, over: SIMD2(width, height), usage: [.shaderRead, .shaderWrite, .renderTarget]), label: "Effects.MetalSurface.Scene")
                }
            held[use] = texture
            return texture
        }
    }
}

final class SurfaceRenderer<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    private struct Run: Sendable {
        let link: SurfaceLink
        let ring: FrameRing
        let session: ComputeEffectSession
        let targets = SurfaceTargets()
    }

    private struct Draft: Sendable {
        let run: Run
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
        var recovery: Task<Void, Never>?
        var rest: Task<Void, Never>?
        var expired = 0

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

        mutating func expire(at now: CFTimeInterval) -> TimeInterval? {
            expired += 1
            let isResting = expired >= pacing.limits.overruns
            var rested = pacing
            rested.rest(at: now)
            (pacing, expired) = isResting ? (rested, 0) : (pacing, expired)
            return isResting ? max(0, rested.resumes - now) : nil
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
                run: run, revision: run.ring.historyRevision, snapshot: active, drawable: drawable, presentation: presentation, clock: clock, context: context,
                pixels: active.drawn.surfacePixels(at: share), attempt: demand.begin(at: now))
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
    var isRecovering: Bool { held.withLock(\.demand.isRecovering) }
    var error: RenderingError? { held.withLock { current in current.demand.faults.refusal ?? current.error } }
    var awaitsFrame: Bool { held.withLock { current in current.snapshot.isActive && current.demand.awaitsFrame } }
    private var wantsFrame: Bool { held.withLock { current in current.rest == nil && current.hasRoom() } }

    // --- [LIFECYCLE]

    @MainActor func update(_ next: SurfaceSnapshot<State>, _ change: SurfaceDemand.Change, on mount: (layer: CAMetalLayer, ring: FrameRing, session: ComputeEffectSession)?) {
        let (isStarting, rest) = held.withLock { current -> (Bool, Task<Void, Never>?) in
            let isAnother = current.snapshot.cadence != next.cadence || !next.isActive
            current.expired = isAnother ? 0 : current.expired
            current.demand.follow(next.cadence, isShown: next.extent != nil)
            current.demand.take(next.change(after: current.snapshot, change))
            current.pacing.target(next.interval, limits: next.configuration.pacing)
            current.clock = next.isActive && !next.budget.isPaused ? current.clock : current.clock.resting()
            current.snapshot = next
            return (next.isActive && current.run == nil, isAnother ? current.rest.take() : nil)
        }
        rest?.cancel()
        let started = mount.flatMap { mount in isStarting ? mount : nil }.map { mount in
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
            (current.clock, current.error, current.expired) = (current.clock.resting(), nil, 0)
            return (current.run.take(), [current.submission.take()?.task, current.recovery.take(), current.rest.take()])
        }
        tasks.forEach { task in task?.cancel() }
        run?.session.isResident = false
        run?.link.end()
    }

    func retry(_ attempt: SurfaceAttempt) -> Bool {
        let link = held.withLock { current in current.demand.retry(attempt) ? current.run?.link : nil }
        link?.wake()
        return link != nil
    }

    // --- [FRAMES]

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) { autoreleasepool { tick(link, update) } }

    private func tick(_ link: CAMetalDisplayLink, _ update: CAMetalDisplayLink.Update) {
        let (drawable, presentation, deadline) = (update.drawable, update.targetPresentationTimestamp, update.targetTimestamp)
        let (extent, now) = (CGSize(width: drawable.texture.width, height: drawable.texture.height), CACurrentMediaTime())
        let (draft, resting) = held.withLock { current -> (Draft?, TimeInterval?) in
            switch current.run {
            case let run? where run.link.owns(link):
                let (active, hasRoom) = (current.snapshot, current.hasRoom())
                let isEligible = hasRoom && active.extent == extent && current.admits(presentation)
                let isTimely = deadline > now
                let most = active.content.program.execution?.maxTicksPerTurn ?? .max
                let isDrawn = isEligible && isTimely && run.link.admits(presentation, most: most)
                let resting = isEligible && !isTimely ? current.expire(at: now) : nil
                current.expired = isDrawn ? 0 : current.expired
                link.isPaused = !hasRoom || resting != nil || isDrawn && current.demand.cadence != .display
                return (isDrawn ? current.draft(on: run, drawable: drawable, presentation: presentation, deadline: deadline, at: now) : nil, resting)
            case .some, nil:
                link.isPaused = true
                return (nil, nil)
            }
        }
        draft.map(draw)
        switch resting {
        case let seconds?: rest(for: seconds)
        case nil: break
        }
    }

    private func rest(for seconds: TimeInterval) {
        let task = Task<Void, Never> { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.rearm(unless: Task.isCancelled)
        }
        held.withLock { current in exchange(&current.rest, with: task) }?.cancel()
    }

    private func rearm(unless isCancelled: Bool) {
        let link = held.withLock { current -> SurfaceLink? in
            current.rest = isCancelled ? current.rest : nil
            return isCancelled ? nil : current.run?.link
        }
        link?.wake()
    }

    private func draw(_ draft: Draft) {
        let (active, program) = (draft.snapshot, draft.snapshot.content.program)
        do throws(RenderingError) {
            let renderer = try Renderer.shared(for: draft.run.ring.device)
            let drawing = try built(draft, by: renderer)
            let sent: Renderer.FrameAttempt? =
                try drawing.passes.isEmpty
                ? nil
                : renderer.trySubmit(drawing.passes, on: draft.run.ring, bundle: program.bundle, drawable: draft.drawable, presentation: .manual, label: active.configuration.label) {
                    () throws(RenderingError) in try allow(draft)
                }
            switch sent {
            case .submitted(let submission)?: finish(draft, submission, clears: drawing.clears)
            case .skipped?: end(draft.attempt)
            case .mustWait?: submit(draft, holding: drawing, by: renderer)
            case nil: skip(draft)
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
        let target = try isDirect ? whole.target : draft.run.targets.texture(.scene, over: draft.pixels, format: format ?? whole.target.pixelFormat, beside: whole.target)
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
            let full = try enlarged ? draft.run.targets.texture(.enlarged, over: draft.snapshot.extent ?? draft.pixels, format: target.pixelFormat, beside: whole.target) : target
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
        held.withLock { current in exchange(&current.submission, with: current.demand.allows(draft.attempt) ? (draft.attempt, task) : nil) }?.task.cancel()
    }

    private func send(_ draft: Draft, holding drawing: Built?, by renderer: Renderer?) async {
        let (program, label) = (draft.snapshot.content.program, draft.snapshot.configuration.label)
        let result = await Result { () async throws(RenderingError) -> (submission: GPUSubmission, clears: Bool)? in
            let renderer =
                switch renderer {
                case let renderer?: renderer
                case nil: try Renderer.shared(for: draft.run.ring.device)
                }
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
        held.withLock { current in current.settle(draft.attempt) }
        switch result {
        case .success(let sent?): finish(draft, sent.submission, clears: sent.clears)
        case .success(nil): skip(draft)
        case .failure(let error): fail(error, draft)
        }
    }

    // --- [ENDINGS]

    private func finish(_ draft: Draft, _ submission: GPUSubmission, clears: Bool) {
        let (session, attempt) = (draft.run.session, draft.attempt)
        let isLatest = held.withLock { current in current.demand.isLatest(attempt) }
        let isFinished = !(isLatest && session.takeFrameRequest()) && !session.isBehind && draft.pixels == draft.snapshot.drawn
        let shown = held.withLock { current -> Draft? in
            let isShown = !Task.isCancelled && current.demand.answer(attempt, isShown: true, isFinished: isFinished)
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
        (active.isObserved ? drawable : nil)?.addPresentedHandler { [events, attempt = draft.attempt, state = active.content.state, lead = active.lead, layer = active.layer] presented in
            let shown = SurfacePresentation(state: state, frame: frame, target: target, presented: presented.presentedTime, gpu: nil)
            events.yield(.presented(shown, drawable: presented.drawableID, attempt: attempt, lead: lead, layer: layer, clears: clears))
        }
        switch (isTransactional, active.content.program.execution) {
        case (false, _): drawable.present()
        case (true, nil): MainActor.assumeIsolated { Self.present(drawable, beside: active.lead) }
        case (true, .some):
            Task { @MainActor [weak self] in
                let isCurrent = self?.held.withLock { current in current.run?.link === draft.run.link && current.demand.isCurrent(draft.attempt) } == true
                Self.present(drawable, beside: isCurrent ? active.lead : nil)
            }
        }
    }

    @MainActor private static func present(_ drawable: any CAMetalDrawable, beside lead: SurfaceLead?) {
        CATransaction.begin()
        lead?.present()
        drawable.present()
        CATransaction.commit()
    }

    private func skip(_ draft: Draft) {
        held.withLock { current in current.clock = current.demand.answer(draft.attempt, isShown: false) ? draft.clock : current.clock }
        end(draft.attempt)
        switch draft.snapshot.lead {
        case let lead?: events.yield(.skipped(lead))
        case nil: break
        }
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
            (isMended ? events : nil)?.yield(.changed(nil))
        case .failure(let error):
            held.withLock { current in
                current.demand.faults.fail(error, of: job.attempt.content)
                current.demand.retry(job.attempt)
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
                current.demand.answer(attempt, isShown: false)
                switch (recovers, error) {
                case (true, let error):
                    current.demand.faults.recover(from: error)
                    current.demand.isRecovering = true
                    current.recovery = Task<Void, Never> { [weak self] in
                        let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                        self?.recover(result, of: ring, in: attempt.generation)
                    }
                case (false, _): break
                }
                return isChanged
            }
        }
        (isChanged ? events : nil)?.yield(.changed(error))
    }

    private func recover(_ result: Result<Void, RenderingError>, of ring: FrameRing, in generation: UInt64) {
        let link = held.withLock { current -> SurfaceLink? in
            let isStopped = current.run?.ring !== ring || current.recovery.take() == nil
            current.demand.isRecovering = current.demand.isRecovering && isStopped
            switch result {
            case _ where isStopped: return nil
            case .success where current.demand.generation != generation: break
            case .success:
                current.error = nil
                current.demand.take(.look)
            case .failure(let failure):
                current.demand.faults.refuse(failure)
                current.error = failure
            }
            return current.run?.link
        }
        events.yield(.changed(result.failure))
        link?.wake()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------
