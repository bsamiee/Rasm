public import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Foundation
public import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalSurfaceRenderThread: Sendable {
    public static let defaultStackSize = 8 * 1024 * 1024
    public static let minimumStackSize = 512 * 1024
}

public struct EmptySurfaceState: Equatable, Hashable, Sendable { public init() {} }

public enum MetalSurfaceScheduling<State: Equatable & Sendable>: Sendable {
    case mainDisplayLink(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case onDemand(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case session(
        cadence: EffectPass.Cadence = .display,
        encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
    case reflected(bundle: Bundle?, passes: @MainActor @Sendable (Frame) throws(RenderingError) -> [Pass])
    case onDemandPasses(state: State, bundle: Bundle?, revision: UInt64? = nil, passes: @MainActor @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass])
    case dedicatedThread(
        stackSize: Int = MetalSurfaceRenderThread.defaultStackSize, state: State,
        encoder: @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case dedicatedSession(
        stackSize: Int = MetalSurfaceRenderThread.defaultStackSize, state: State, cadence: EffectPass.Cadence = .display,
        encoder: @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
    case dedicatedPasses(
        stackSize: Int = MetalSurfaceRenderThread.defaultStackSize, state: State, bundle: Bundle?, cadence: EffectPass.Cadence = .display, revision: UInt64? = nil,
        passes: @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass])
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GPUCircuitBreaker: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case closed
        case open(remainingSkips: Int)
        case halfOpen
    }

    public let frameBudgetSeconds: TimeInterval
    public let tripConsecutiveOverruns: Int
    public let cooldownFrames: Int
    public private(set) var consecutiveOverruns: Int
    public private(set) var totalOverruns: Int
    public private(set) var phase: Phase

    public init(frameBudgetSeconds: TimeInterval = 0.008, tripConsecutiveOverruns: Int = 3, cooldownFrames: Int = 30) {
        self.frameBudgetSeconds = max(0.001, frameBudgetSeconds)
        self.tripConsecutiveOverruns = max(1, tripConsecutiveOverruns)
        self.cooldownFrames = max(1, cooldownFrames)
        self.consecutiveOverruns = 0
        self.totalOverruns = 0
        self.phase = .closed
    }

    public var isTripped: Bool {
        switch phase {
        case .open: true
        case .closed, .halfOpen: false
        }
    }

    public mutating func shouldAttemptFrame() -> Bool {
        switch phase {
        case .closed, .halfOpen: return true
        case .open(let remaining):
            phase = remaining <= 1 ? .halfOpen : .open(remainingSkips: remaining - 1)
            return false
        }
    }

    public mutating func recordCommitDuration(_ duration: TimeInterval, available: TimeInterval? = nil) {
        switch duration {
        case 0... where duration.isFinite:
            let estimated = available.flatMap { $0.isFinite && $0 > 0 ? max(0.001, $0) : nil }
            let isOverrun = duration > min(frameBudgetSeconds, estimated ?? frameBudgetSeconds)
            consecutiveOverruns = isOverrun ? consecutiveOverruns + 1 : 0
            totalOverruns += isOverrun ? 1 : 0
            phase =
                switch (isOverrun, phase, consecutiveOverruns >= tripConsecutiveOverruns) {
                case (true, .halfOpen, _), (true, _, true): .open(remainingSkips: cooldownFrames)
                case (true, _, false): phase
                case (false, _, _): .closed
                }
        default: ()
        }
    }

    public mutating func reset() {
        consecutiveOverruns = 0
        phase = .closed
    }
}

public struct MetalSurfaceConfiguration: Equatable, Sendable {
    public enum DrawableAccess: Sendable {
        case renderAttachment
        case shaderReadWrite
    }

    public enum Presentation: Equatable, Sendable {
        case immediate
        case afterMinimumDuration(TimeInterval)
        case onRequest(UUID?)

        fileprivate var isOnRequest: Bool {
            switch self {
            case .onRequest: true
            case .immediate, .afterMinimumDuration: false
            }
        }

        fileprivate var request: UUID? {
            switch self {
            case .onRequest(let request): request
            case .immediate, .afterMinimumDuration: nil
            }
        }
    }

    package enum EmptyFrame: Sendable {
        case skip
        case clear
    }

    public var pixels: PixelContract
    public var preferredMinimumFrameRate: Float
    public var preferredMaximumFrameRate: Float
    public var preferredFrameRate: Float
    public var presentsWithTransaction: Bool
    public var ringDepth: RingDepth
    public var presentation: Presentation
    public var frameBudgetSeconds: TimeInterval
    public var drawableAccess: DrawableAccess
    public var preferredFrameLatency: Float?
    public var maximumFrameDelta: TimeInterval?
    public var dynamicRangePreference: SurfaceDynamicRange?
    package var contentsGravity: CALayerContentsGravity?
    package var emptyFrame: EmptyFrame = .skip

    public init(
        pixels: PixelContract = .edr, preferredMinimumFrameRate: Float = 0, preferredMaximumFrameRate: Float = 0, preferredFrameRate: Float = 0, presentsWithTransaction: Bool = false,
        ringDepth: RingDepth = .triple, presentation: Presentation = .immediate, frameBudgetSeconds: TimeInterval = 1.0 / 60.0, drawableAccess: DrawableAccess = .shaderReadWrite,
        preferredFrameLatency: Float? = nil, maximumFrameDelta: TimeInterval? = 0.1, dynamicRangePreference: SurfaceDynamicRange? = nil
    ) {
        self.pixels = pixels
        self.preferredMinimumFrameRate = preferredMinimumFrameRate
        self.preferredMaximumFrameRate = preferredMaximumFrameRate
        self.preferredFrameRate = preferredFrameRate
        self.presentsWithTransaction = presentsWithTransaction
        self.ringDepth = ringDepth
        self.presentation = presentation
        self.frameBudgetSeconds = frameBudgetSeconds
        self.drawableAccess = drawableAccess
        self.preferredFrameLatency = preferredFrameLatency
        self.maximumFrameDelta = maximumFrameDelta
        self.dynamicRangePreference = dynamicRangePreference
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }

    var frameRateRange: CAFrameRateRange {
        let ceiling = [preferredMaximumFrameRate, preferredFrameRate, preferredMinimumFrameRate].first { $0.isFinite && $0 > 0 }
        switch ceiling {
        case let maximum?:
            let minimum = preferredMinimumFrameRate.isFinite ? min(max(0, preferredMinimumFrameRate), maximum) : 0
            let preferred = preferredFrameRate.isFinite && preferredFrameRate > 0 ? min(max(minimum, preferredFrameRate), maximum) : nil
            return CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: preferred)
        case nil: return .default
        }
    }

    fileprivate var attachmentColorSpace: PixelColorSpace { pixels.drawableColorSpace.stored(in: pixels.drawablePixelFormat) }

    fileprivate var drawablePresentation: DrawablePresentation { presentsWithTransaction ? .manual : .immediate }

    func resolvedFrameRateRange(renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        let range = frameRateRange
        let limit = renderActivity.merged(with: budget.activity).effectiveHz.flatMap { $0 > 0 ? Float($0) : nil }
        let presentationLimit = Float(1 / minimumPresentationInterval)
        let cap = [limit, range.maximum > 0 ? range.maximum : nil, presentationLimit.isFinite ? presentationLimit : nil].compactMap(\.self).min()
        return cap.map { maximum in
            let minimum = min(range.minimum, maximum)
            let preferred = range.preferred.map { min(max($0, minimum), maximum) } ?? maximum
            return CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: preferred)
        } ?? .default
    }

    fileprivate var minimumPresentationInterval: TimeInterval {
        switch presentation {
        case .afterMinimumDuration(let duration) where duration.isFinite: max(0, duration)
        case .immediate, .onRequest, .afterMinimumDuration: 0
        }
    }
}

internal struct SurfaceRenderClock: Sendable {
    private var elapsed: Double = 0
    private var previousPresentation: Double?
    private var lastSubmission: Double?

    var paused: Self {
        var copy = self
        copy.previousPresentation = nil
        return copy
    }

    func admits(presentation: CFTimeInterval, configuration: MetalSurfaceConfiguration) -> Bool {
        let interval = configuration.minimumPresentationInterval
        let tolerance = min(0.0005, interval * 0.05)
        return lastSubmission.map { previous in presentation - previous + tolerance >= interval } ?? true
    }

    func advancing(
        presentation: CFTimeInterval, deadline: CFTimeInterval?, context: EffectContext, configuration: MetalSurfaceConfiguration, budget: EffectBudget, nominalInterval: TimeInterval? = nil
    ) -> (clock: Self, context: EffectContext) {
        let raw = budget.isPaused ? 0 : previousPresentation.map { max(0, presentation - $0) } ?? 0
        let step = configuration.maximumFrameDelta.flatMap { cap in cap.isFinite && cap > 0 ? min(raw, cap) : nil } ?? raw
        var clock = self
        clock.elapsed += step
        clock.previousPresentation = budget.isPaused ? nil : presentation
        clock.lastSubmission = presentation
        let timing = EffectContext.FrameTiming(presentationTimestamp: presentation, submissionDeadline: deadline, elapsed: step, nominalInterval: nominalInterval)
        return (clock, context.withTime(clock.elapsed, destination: configuration.attachmentColorSpace, frameTiming: timing))
    }

    fileprivate func admits(_ tick: SurfaceTick, configuration: MetalSurfaceConfiguration) -> Bool { admits(presentation: tick.presentation, configuration: configuration) }

    fileprivate func advancing(
        to tick: SurfaceTick, context: EffectContext, configuration: MetalSurfaceConfiguration, budget: EffectBudget, nominalInterval: TimeInterval? = nil
    ) -> (clock: Self, context: EffectContext) {
        advancing(presentation: tick.presentation, deadline: tick.deadline, context: context, configuration: configuration, budget: budget, nominalInterval: nominalInterval)
    }
}

private struct SurfaceTick: Sendable {
    let drawable: any CAMetalDrawable
    let presentation: CFTimeInterval
    let deadline: CFTimeInterval

    init(_ update: CAMetalDisplayLink.Update) {
        drawable = update.drawable
        presentation = update.targetPresentationTimestamp
        deadline = update.targetTimestamp
    }

    var extent: CGSize { CGSize(width: drawable.texture.width, height: drawable.texture.height) }
    var gpuTime: TimeInterval { presentation - deadline }

    func validate() throws(RenderingError) {
        switch deadline - CACurrentMediaTime() {
        case 0... where !Task.isCancelled: ()
        default: throw .init(.cancelled)
        }
    }

    func present(_ ticket: GPUSubmission?, transactionally: Bool) {
        switch (ticket, transactionally ? PresentationMode.transactional : .async) {
        case (.some, .transactional):
            CATransaction.begin()
            drawable.present()
            CATransaction.commit()
        default: ()
        }
    }

    private enum PresentationMode {
        case transactional
        case async
    }

    func clear(on ring: FrameRing, presentation: DrawablePresentation, validate: () throws(RenderingError) -> Void, observePresentation: () -> Void) throws(RenderingError) -> GPUSubmission? {
        let label = "Clear drawable"
        let nextDrawable = { drawable }
        return try ring.trySubmit(drawable: nextDrawable, presentation: presentation, label: label) { graph throws(RenderingError) in
            try validate()
            try graph.renderPass(descriptor: .color(drawable.texture, load: .clear), label: label) { _ in }
            try validate()
            observePresentation()
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class PresentationGate: Sendable {
    private let committed = Atomic(false)

    func markCommitted() { committed.store(true, ordering: .releasing) }

    func setCommitted(_ value: Bool) { committed.store(value, ordering: .releasing) }

    var isCommitted: Bool { committed.load(ordering: .acquiring) }
}

private final class SurfacePresentationRequests: Sendable {
    private struct Request: Sendable {
        let id: UUID
        var frame: (id: Int, submitted: Bool)?
    }

    private let state = Mutex<Request?>(nil)

    func update(_ presentation: MetalSurfaceConfiguration.Presentation) {
        let request = presentation.request
        state.withLock { current in
            switch current?.id {
            case request: ()
            default: current = request.map { Request(id: $0) }
            }
        }
    }

    func needsFrame(for presentation: MetalSurfaceConfiguration.Presentation) -> Bool {
        switch presentation {
        case .onRequest(let request?): state.withLock { $0?.id == request && $0?.frame?.submitted != true }
        case .onRequest(nil): false
        case .immediate, .afterMinimumDuration: true
        }
    }

    func record(_ submitted: Bool, drawableID: Int, for presentation: MetalSurfaceConfiguration.Presentation) {
        switch presentation.request {
        case let id?:
            state.withLock { current in
                switch current {
                case let request? where request.id == id && (request.frame.map { drawableID > $0.id || (drawableID == $0.id && !submitted) } ?? true): current?.frame = (drawableID, submitted)
                default: ()
                }
            }
        case nil: ()
        }
    }

    func reset() { state.withLock { $0?.frame = nil } }
}

private struct BackgroundRenderSnapshot<State: Equatable & Sendable>: Sendable {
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
    var observePresentation: (@Sendable (State, any CAMetalDrawable, PresentationGate) -> Void)?

    var isActive: Bool { visibleExtent != nil && !renderActivity.isPaused && budget.permitsShaders && configuration.presentation != .onRequest(nil) }

    var isDemandDriven: Bool { cadence == .demand || budget.isPaused || configuration.presentation.isOnRequest }
}

private final class BackgroundRenderDelegate<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    let frameRing: FrameRing
    let session: ComputeEffectSession
    private let requests: SurfacePresentationRequests

    private struct Lifecycle: Sendable {
        enum Completion: Equatable, Sendable {
            case pending
            case finished
        }

        var snapshot: BackgroundRenderSnapshot<State>
        var clock = SurfaceRenderClock()
        var generation: UInt64 = 0
        var revision: UInt64 = 0
        var staticFrame: (revision: UInt64, completion: Completion)?
        var isPreparing = false
        var preparation: Task<Void, Never>?
        var completions: [GPUCommitMetrics.ID: Task<Void, Never>] = [:]
        var recovery: Task<Void, Never>?

        enum InvalidationScope: Sendable {
            case preparation
            case all
        }

        mutating func invalidate(pausingClock: Bool = true, scope: InvalidationScope = .preparation) -> [Task<Void, Never>] {
            clock = pausingClock ? clock.paused : clock
            generation &+= 1
            isPreparing = false
            let cancelledPreparation = [preparation.take()].compactMap(\.self)
            switch scope {
            case .preparation: return cancelledPreparation
            case .all:
                let activeCompletions = Array(completions.values)
                completions.removeAll(keepingCapacity: true)
                return cancelledPreparation + [recovery.take()].compactMap(\.self) + activeCompletions
            }
        }
    }

    private let circuitBreaker: Mutex<GPUCircuitBreaker>
    private let lifecycle: Mutex<Lifecycle>
    private let failures = Mutex<(error: RenderingError?, recovering: Bool)>((nil, false))

    init(snapshot: BackgroundRenderSnapshot<State>, frameRing: FrameRing, session: ComputeEffectSession, requests: SurfacePresentationRequests) {
        self.frameRing = frameRing
        self.session = session
        self.requests = requests
        self.lifecycle = Mutex(Lifecycle(snapshot: snapshot))
        self.circuitBreaker = Mutex(GPUCircuitBreaker(frameBudgetSeconds: snapshot.configuration.frameBudgetSeconds))
        super.init()
    }

    func updateBudget(_ seconds: TimeInterval) { circuitBreaker.withLock { $0 = GPUCircuitBreaker(frameBudgetSeconds: seconds) } }

    var currentCircuitBreaker: GPUCircuitBreaker { circuitBreaker.withLock { $0 } }
    var lastError: RenderingError? { failures.withLock { $0.error } }

    func update(_ snapshot: BackgroundRenderSnapshot<State>, invalidatingFrame: Bool) -> Bool {
        let (outdated, needsFrame) = lifecycle.withLock { current in
            let previous = current.snapshot
            current.snapshot = snapshot
            let requestChanged = previous.configuration.presentation != snapshot.configuration.presentation && snapshot.configuration.presentation.isOnRequest
            let pausesClock = previous.visibleExtent != snapshot.visibleExtent || (snapshot.budget.isPaused && !previous.budget.isPaused) || !snapshot.isActive
            let redraw = invalidatingFrame || pausesClock || requestChanged
            current.revision &+= redraw ? 1 : 0
            let outdated = (pausesClock || requestChanged) ? current.invalidate(pausingClock: pausesClock) : []
            let alreadyRendered = snapshot.isDemandDriven && current.staticFrame?.revision == current.revision && current.staticFrame?.completion == .finished
            return (outdated, snapshot.isActive && !alreadyRendered && requests.needsFrame(for: snapshot.configuration.presentation))
        }
        outdated.forEach { task in task.cancel() }
        let policy: ComputeEffectSession.ResidencyPolicy =
            switch (snapshot.isActive, snapshot.isDemandDriven) {
            case (false, _): .dormant
            case (true, true): .onDemand
            case (true, false): .resident
            }
        session.setResidencyPolicy(policy)
        return needsFrame
    }

    func stop() {
        let outdated = lifecycle.withLock { current in
            current.snapshot.visibleExtent = nil
            return current.invalidate(pausingClock: true, scope: .all)
        }
        failures.withLock { state in state.recovering = false }
        outdated.forEach { task in task.cancel() }
        session.endResidency()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let tick = SurfaceTick(update)
        let (active, generation, revision, clock, staticFrame) = lifecycle.withLock { current in
            let completion = current.snapshot.isDemandDriven && current.staticFrame?.revision == current.revision ? current.staticFrame?.completion : nil
            return (current.snapshot, current.generation, current.revision, current.clock, completion)
        }
        let room = frameRing.inFlightCount < active.configuration.ringDepth.rawValue
        switch (active.visibleExtent, staticFrame) {
        case (_, .pending): ()
        case (_, _) where !requests.needsFrame(for: active.configuration.presentation): link.isPaused = true
        case (_, .finished): link.isPaused = true
        case (let size?, nil)
        where active.isActive && size == tick.extent && room && clock.admits(tick, configuration: active.configuration) && !failures.withLock(\.recovering)
            && reservePreparation(generation, onDemand: active.isDemandDriven):
            let (nextClock, context) = clock.advancing(to: tick, context: active.context, configuration: active.configuration, budget: active.budget, nominalInterval: active.nominalInterval)
            do throws(RenderingError) {
                try tick.validate()
                switch active.program {
                case .direct(let encode):
                    defer { finishPreparation(generation) }
                    let nextDrawable = { tick.drawable }
                    let gate = PresentationGate()
                    let ticket = try frameRing.trySubmit(drawable: nextDrawable, presentation: active.configuration.drawablePresentation, label: "Effects.MetalSurface.Dedicated") {
                        graph throws(RenderingError) in
                        try validate(tick, generation: generation)
                        let encoding = EffectLibrary.$prepared.withValue(active.preparedLibrary) {
                            Result { () throws(RenderingError) in try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.state, context, active.budget) }
                        }
                        try encoding.get()
                        try validate(tick, generation: generation)
                        gate.markCommitted()
                        active.observePresentation?(active.state, tick.drawable, gate)
                    }
                    tick.present(ticket, transactionally: active.configuration.presentsWithTransaction)
                    commit(ticket, clock: nextClock, generation: generation, revision: revision, tick: tick)
                case .session(let encode):
                    defer { finishPreparation(generation) }
                    let nextDrawable = { tick.drawable }
                    let gate = PresentationGate()
                    let ticket = try frameRing.trySubmit(drawable: nextDrawable, presentation: active.configuration.drawablePresentation, label: "Effects.MetalSurface.Dedicated") {
                        graph throws(RenderingError) in
                        try validate(tick, generation: generation)
                        try session.useResidency(in: graph)
                        let encoding = EffectLibrary.$prepared.withValue(active.preparedLibrary) {
                            Result { () throws(RenderingError) in try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.state, context, active.budget, session) }
                        }
                        try encoding.get()
                        try validate(tick, generation: generation)
                        gate.markCommitted()
                        active.observePresentation?(active.state, tick.drawable, gate)
                    }
                    tick.present(ticket, transactionally: active.configuration.presentsWithTransaction)
                    commit(ticket, clock: nextClock, generation: generation, revision: revision, tick: tick)
                case .passes(let renderer, let bundle, let make):
                    let target = renderer.frame(for: tick.drawable.texture, at: context.time, on: frameRing)
                    let passes = try make(target, active.state, context, active.budget)
                    try submit(passes, using: renderer, bundle: bundle, tick: tick, active: active, clock: nextClock, generation: generation, revision: revision)
                }
            } catch {
                finishPreparation(generation)
                recordFailure(error, budget: active.configuration.frameBudgetSeconds)
            }
        default: ()
        }
    }

    private func reservePreparation(_ generation: UInt64, onDemand: Bool) -> Bool {
        lifecycle.withLock { current in
            switch (current.generation, current.isPreparing) {
            case (generation, false):
                let attempt = onDemand || circuitBreaker.withLock { $0.shouldAttemptFrame() }
                current.isPreparing = attempt
                return attempt
            default: return false
            }
        }
    }

    private func submit(
        _ passes: [Pass], using renderer: Renderer, bundle: Bundle?, tick: SurfaceTick, active: BackgroundRenderSnapshot<State>, clock: SurfaceRenderClock, generation: UInt64, revision: UInt64
    ) throws(RenderingError) {
        switch (passes.first, active.configuration.emptyFrame) {
        case (nil, .skip):
            lifecycle.withLock { current in
                switch current.generation {
                case generation:
                    current.isPreparing = false
                    current.staticFrame = (revision, .finished)
                default: ()
                }
            }
        case (nil, .clear):
            let gate = PresentationGate()
            let ticket = try tick.clear(
                on: frameRing, presentation: active.configuration.drawablePresentation, validate: { () throws(RenderingError) in try validate(tick, generation: generation) },
                observePresentation: {
                    gate.markCommitted()
                    active.observePresentation?(active.state, tick.drawable, gate)
                })
            tick.present(ticket, transactionally: active.configuration.presentsWithTransaction)
            commit(ticket, clock: clock, generation: generation, revision: revision, tick: tick)
            finishPreparation(generation)
        case (.some, _):
            lifecycle.withLock { current in
                switch current.generation {
                case generation:
                    current.preparation = Task { [weak self, frameRing] in
                        defer { self?.finishPreparation(generation) }
                        do throws(RenderingError) {
                            let gate = PresentationGate()
                            active.observePresentation?(active.state, tick.drawable, gate)
                            let ticket = try await renderer.submit(
                                passes, on: frameRing, bundle: bundle, drawable: tick.drawable, presentation: active.configuration.drawablePresentation, label: "Effects.MetalSurface.Dedicated",
                                validate: { [weak self] () throws(RenderingError) in
                                    switch self {
                                    case let owner?: try owner.validate(tick, generation: generation)
                                    case nil: throw .init(.cancelled)
                                    }
                                })
                            let transactional = active.configuration.presentsWithTransaction
                            let scheduled = !transactional || !Task.isCancelled
                            gate.setCommitted(scheduled)
                            tick.present(ticket, transactionally: transactional && scheduled)
                            self?.commit(ticket, clock: clock, generation: generation, revision: revision, tick: tick, scheduled: scheduled)
                        } catch { self?.recordFailure(error, budget: active.configuration.frameBudgetSeconds) }
                    }
                default: ()
                }
            }
        }
    }

    private func validate(_ tick: SurfaceTick, generation: UInt64) throws(RenderingError) {
        let validTick: SurfaceTick? = lifecycle.withLock { current in current.generation == generation && requests.needsFrame(for: current.snapshot.configuration.presentation) ? tick : nil }
        switch validTick {
        case let tick?: try tick.validate()
        case nil: throw .init(.cancelled)
        }
    }

    private func finishPreparation(_ generation: UInt64) {
        lifecycle.withLock { current in
            switch current.generation {
            case generation:
                current.isPreparing = false
                current.preparation = nil
            default: ()
            }
        }
    }

    private func commit(_ ticket: GPUSubmission?, clock: SurfaceRenderClock, generation: UInt64, revision: UInt64, tick: SurfaceTick, scheduled: Bool = true) {
        let available = tick.gpuTime
        switch ticket {
        case let ticket?:
            let submissionID = ticket.id
            let drawableID = tick.drawable.drawableID
            let presentation = lifecycle.withLock { current -> MetalSurfaceConfiguration.Presentation? in
                switch (current.generation, scheduled) {
                case (generation, true):
                    let presentation = current.snapshot.configuration.presentation
                    requests.record(true, drawableID: drawableID, for: presentation)
                    current.clock = clock
                    current.staticFrame = (revision, .pending)
                    return presentation
                default: return nil
                }
            }
            let completion = Task { [weak self] in
                let result = await Result { () async throws(RenderingError) in try await ticket.completion() }
                self?.finish(result, submissionID: submissionID, generation: generation, revision: revision, available: available, presentation: presentation, drawableID: drawableID)
            }
            let orphan = lifecycle.withLock { current -> Task<Void, Never>? in
                switch current.generation {
                case generation:
                    current.completions[submissionID] = completion
                    return nil
                default: return completion
                }
            }
            orphan?.cancel()
        case nil: ()
        }
    }

    private func finish(
        _ result: Result<GPUCommitMetrics, RenderingError>, submissionID: GPUCommitMetrics.ID, generation: UInt64, revision: UInt64, available: TimeInterval,
        presentation: MetalSurfaceConfiguration.Presentation?, drawableID: Int
    ) {
        let activeGeneration = lifecycle.withLock { current in
            current.completions.removeValue(forKey: submissionID)
            switch (current.generation, current.staticFrame?.revision, result) {
            case (generation, .some(revision), .success): current.staticFrame = (revision, .finished)
            case (generation, .some(revision), .failure):
                current.staticFrame = nil
                switch presentation {
                case let presentation?: requests.record(false, drawableID: drawableID, for: presentation)
                case nil: ()
                }
            default: ()
            }
            return current.generation
        }
        switch (activeGeneration, result) {
        case (generation, .success(let metrics)):
            failures.withLock { $0.error = nil }
            circuitBreaker.withLock { $0.recordCommitDuration(max(0, metrics.gpuEndTime - metrics.gpuStartTime), available: available) }
        case (_, .failure(let error)): recordFailure(error, budget: currentCircuitBreaker.frameBudgetSeconds)
        case (_, .success): ()
        }
    }

    private func recordFailure(_ error: RenderingError, budget: TimeInterval) {
        switch error.reason {
        case .cancelled: ()
        default:
            circuitBreaker.withLock { breaker in breaker.recordCommitDuration(budget + 1) }
            let recoveryRing: FrameRing? = failures.withLock { state in
                state.error = error
                switch (state.recovering, frameRing.faultedSubmissionID) {
                case (false, .some):
                    state.recovering = true
                    return frameRing
                case (true, _), (_, nil): return nil
                }
            }
            switch recoveryRing {
            case let ring?:
                let task = Task { [weak self] in
                    defer {
                        self?.failures.withLock { $0.recovering = false }
                        self?.lifecycle.withLock { current in current.recovery = nil }
                    }
                    do throws(RenderingError) {
                        try await ring.recoverFromFault()
                        self?.circuitBreaker.withLock { $0.reset() }
                    } catch { self?.failures.withLock { $0.error = error } }
                }
                let previous = lifecycle.withLock { current -> Task<Void, Never>? in
                    let prior = current.recovery
                    current.recovery = task
                    return prior
                }
                previous?.cancel()
            case nil: ()
            }
        }
    }
}

private final class DedicatedDisplayLinkRunner: Thread {
    enum Playback: Equatable, Sendable {
        case playing(range: CAFrameRateRange, latency: Float)
        case paused
        case stopped
    }

    private let state = Mutex<(playback: Playback, wakeup: (CFRunLoop, CFRunLoopSource)?)>((.paused, nil))
    private let displayLink: CAMetalDisplayLink

    init(stackSize: Int, displayLink: CAMetalDisplayLink) {
        self.displayLink = displayLink
        super.init()
        name = "Effects.MetalSurface.RenderThread"
        qualityOfService = .userInteractive
        self.stackSize = stackSize
        start()
    }

    deinit { update(.stopped) }

    func update(_ playback: Playback) {
        switch playback {
        case .stopped: cancel()
        case .playing, .paused: ()
        }
        state.withLock { current in
            current.playback = playback
            switch current.wakeup {
            case (let loop, let source)?:
                CFRunLoopSourceSignal(source)
                CFRunLoopWakeUp(loop)
            case nil: ()
            }
        }
    }

    override func main() {
        var sourceContext = unsafe CFRunLoopSourceContext()
        unsafe sourceContext.info = Unmanaged.passUnretained(self).toOpaque()
        unsafe sourceContext.perform = { info in
            switch unsafe info {
            case let pointer?:
                let runner = unsafe Unmanaged<DedicatedDisplayLinkRunner>.fromOpaque(pointer).takeUnretainedValue()
                runner.applyPlayback(in: CFRunLoopGetCurrent())
            case nil: ()
            }
        }
        switch (CFRunLoopGetCurrent(), unsafe CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext)) {
        case (let loop?, let source?):
            CFRunLoopAddSource(loop, source, CFRunLoopMode.commonModes)
            displayLink.add(to: .current, forMode: .common)
            let initial = state.withLock { current -> Playback in
                current.wakeup = (loop, source)
                return current.playback
            }
            displayLink.isPaused = true
            switch initial {
            case .stopped: ()
            case .paused, .playing:
                CFRunLoopSourceSignal(source)
                CFRunLoopRun()
            }
            state.withLock { $0.wakeup = nil }
            displayLink.invalidate()
            CFRunLoopSourceInvalidate(source)
        default: displayLink.invalidate()
        }
    }

    private func applyPlayback(in loop: CFRunLoop) {
        switch state.withLock(\.playback) {
        case .playing(let range, let latency):
            displayLink.preferredFrameRateRange = range
            displayLink.preferredFrameLatency = latency
            displayLink.isPaused = false
        case .paused: displayLink.isPaused = true
        case .stopped: CFRunLoopStop(loop)
        }
    }
}

@MainActor public final class MetalSurfaceView<State: Equatable & Sendable>: NSView, CAMetalDisplayLinkDelegate {
    private enum Preparation {
        case pending(Task<Void, Never>)
        case ready(renderer: Renderer, library: PipelineLibrary?)
        case failed(RenderingError)
    }

    // --- [STATE]

    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var renderActivity: RenderActivity
    private var scheduling: MetalSurfaceScheduling<State>
    private var pipelines: Set<EffectLibrary.Pipeline>
    private var preparation: Preparation?
    private var frameRing: FrameRing?
    private var displayLink: CAMetalDisplayLink?
    private var windowObservers: [NotificationCenter.ObservationToken] = []
    private var dedicated: (delegate: BackgroundRenderDelegate<State>, runner: DedicatedDisplayLinkRunner, stackSize: Int)?
    private var reflectedSubmission: Task<Void, Never>?
    private var completionTasks: [GPUCommitMetrics.ID: Task<Void, Never>] = [:]
    private var pendingRedraw = false
    private var generation: UInt64 = 0
    private var clock = SurfaceRenderClock()
    private let requests = SurfacePresentationRequests()
    private var recovery: Task<Void, Never>?
    private var circuitBreaker: GPUCircuitBreaker
    private var lastSubmittedSize: CGSize = .zero
    private var pipelineError: RenderingError?
    private var presentationGeneration: UInt64 = 0
    private var lastPresentation: (order: (CFTimeInterval, Int), state: State?)?
    fileprivate var onPresentation: (@MainActor @Sendable (State?) -> Void)?
    fileprivate var onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?
    public private(set) var metalLayer: CAMetalLayer?
    public private(set) var computeSession: ComputeEffectSession?
    public private(set) var capabilities: SurfaceCapabilities?
    public private(set) var status: MetalSurfaceStatus = .idle

    public var lastPipelineError: RenderingError? {
        switch dedicated {
        case let active?: active.delegate.lastError
        case nil:
            switch preparation {
            case .failed(let error): error
            default: pipelineError
            }
        }
    }

    public var currentCircuitBreaker: GPUCircuitBreaker { dedicated?.delegate.currentCircuitBreaker ?? circuitBreaker }

    // --- [INITIALIZATION]

    public init(
        scheduling: MetalSurfaceScheduling<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), context: EffectContext = .idle, budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active, pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        self.configuration = configuration
        self.context = context
        self.budget = budget
        self.renderActivity = renderActivity
        self.scheduling = scheduling
        self.pipelines = pipelines
        self.circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
        super.init(frame: .zero)
        requests.update(configuration.presentation)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        mountDrawableLayer()
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        onPresentation = nil
        onStatusChange = nil
        tearDown()
    }

    // --- [LIFECYCLE]

    public func update(
        configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity, scheduling: MetalSurfaceScheduling<State>,
        pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        let requestChanged = self.configuration.presentation.isOnRequest && configuration.presentation.isOnRequest && self.configuration.presentation != configuration.presentation
        let needsLayerUpdate = requestChanged ? self.configuration.with({ $0.presentation = configuration.presentation }) != configuration : self.configuration != configuration
        let previousPixels = self.configuration.pixels
        let drawableChanged =
            previousPixels.drawablePixelFormat != configuration.pixels.drawablePixelFormat || previousPixels.drawableColorSpace != configuration.pixels.drawableColorSpace
            || self.configuration.ringDepth != configuration.ringDepth || self.configuration.drawableAccess != configuration.drawableAccess || self.configuration.contentsGravity != configuration.contentsGravity
        let previousBudgetSeconds = self.configuration.frameBudgetSeconds
        let preparationChanged = self.pipelines != pipelines
        let schedulingChanged =
            switch (self.scheduling, scheduling) {
            case (.mainDisplayLink, .mainDisplayLink), (.onDemand, .onDemand), (.session, .session), (.dedicatedThread, .dedicatedThread), (.dedicatedSession, .dedicatedSession),
                (.reflected, .reflected), (.onDemandPasses, .onDemandPasses), (.dedicatedPasses, .dedicatedPasses):
                false
            default: true
            }
        let contentChanged =
            switch (self.scheduling, scheduling) {
            case (.onDemandPasses(let previous, let previousBundle, let previousRevision?, _), .onDemandPasses(let state, let bundle, let revision?, _)):
                previousRevision != revision || previousBundle != bundle || previous != state
            case (.dedicatedPasses(_, let previous, let previousBundle, let previousCadence, let previousRevision?, _), .dedicatedPasses(_, let state, let bundle, let cadence, let revision?, _)):
                previousRevision != revision || previousBundle != bundle || previous != state || previousCadence != cadence
            default: true
            }
        let invalidatesDemand = contentChanged || preparationChanged || self.configuration != configuration || self.context != context || self.budget != budget || self.renderActivity != renderActivity
        self.configuration = configuration
        requests.update(configuration.presentation)
        self.context = context
        clock = budget.isPaused ? clock.paused : clock
        self.budget = budget
        self.renderActivity = renderActivity
        self.scheduling = scheduling
        self.pipelines = pipelines

        switch configuration.frameBudgetSeconds {
        case previousBudgetSeconds: ()
        default:
            circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
            dedicated?.delegate.updateBudget(configuration.frameBudgetSeconds)
        }
        switch (drawableChanged, schedulingChanged || preparationChanged, needsLayerUpdate) {
        case (true, _, _): releaseDrawableLayer()
        case (false, true, _):
            stopScheduling()
            resetPreparation()
            configureLayer()
        case (false, false, true):
            stopScheduling()
            configureLayer()
        case (false, false, false) where requestChanged: reflectedSubmission?.cancel()
        case (false, false, false): ()
        }
        syncScheduling(invalidatingDemand: invalidatesDemand)
    }

    public func requestRedraw() {
        switch scheduling {
        case .onDemand, .onDemandPasses, .session(.demand, _):
            pendingRedraw = true
            switch preparation {
            case .failed:
                resetPreparation()
                syncScheduling()
            default: armDemandFrame()
            }
        case .dedicatedPasses(_, _, _, .demand, _, _), .dedicatedSession(_, _, .demand, _): syncScheduling(invalidatingDemand: true)
        case .mainDisplayLink, .session(.display, _), .reflected, .dedicatedThread, .dedicatedSession(_, _, .display, _), .dedicatedPasses: ()
        }
    }

    public func tearDown() {
        windowObservers = []
        releaseDrawableLayer()
    }

    public override func layout() {
        super.layout()
        switch updateDrawableSize() {
        case .resized:
            stopMainDisplayLink()
            syncScheduling(invalidatingDemand: true)
        case .unchanged: ()
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch unsafe window {
        case let current? where newWindow !== current:
            windowObservers = []
            releaseDrawableLayer()
        default: ()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers =
            unsafe window.map { window in
                [
                    NotificationCenter.default.addObserver(of: window, for: NSWindow.DidChangeOcclusionStateMessage.self) { [weak self] _ in self?.syncScheduling() },
                    NotificationCenter.default.addObserver(of: window, for: NSWindow.DidChangeScreenMessage.self) { [weak self] _ in self?.refreshDisplayCapabilities() },
                    NotificationCenter.default.addObserver(of: window, for: NSWindow.DidChangeScreenProfileMessage.self) { [weak self] _ in self?.refreshDisplayCapabilities() },
                    NotificationCenter.default.addObserver(of: window, for: NSWindow.DidBecomeKeyMessage.self) { [weak self] _ in self?.configureLayer() },
                    NotificationCenter.default.addObserver(of: window, for: NSWindow.DidResignKeyMessage.self) { [weak self] _ in self?.configureLayer() }
                ]
            } ?? []
        refreshDisplayCapabilities()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        stopScheduling()
        publishStatus()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshDisplayCapabilities()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        switch (metalLayer, unsafe window?.backingScaleFactor) {
        case (let layer?, let scale?) where configuration.contentsGravity != nil && layer.contentsScale != scale: releaseDrawableLayer()
        default: updateDrawableSize()
        }
        refreshDisplayCapabilities(invalidatingDemand: true)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncScheduling(invalidatingDemand: true)
    }

    public nonisolated func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let origin = ObjectIdentifier(link)
        let tick = SurfaceTick(update)
        MainActor.assumeIsolated {
            switch displayLink {
            case let current? where ObjectIdentifier(current) == origin: processDisplayTick(tick)
            default: ()
            }
        }
    }

    // --- [RENDERING]

    private var isAttachedToWindow: Bool { !isHiddenOrHasHiddenAncestor && (unsafe window != nil) }

    private var hasVisibleDrawable: Bool { isAttachedToWindow && lastSubmittedSize.width > 0 && lastSubmittedSize.height > 0 && (unsafe window?.occlusionState.contains(.visible) == true) }

    private var canSubmit: Bool { hasVisibleDrawable && !renderActivity.isPaused && budget.permitsShaders && (!needsPreparation || prepared != nil) }

    private var needsPreparation: Bool {
        switch scheduling {
        case .reflected, .onDemandPasses, .dedicatedPasses: true
        case .mainDisplayLink, .onDemand, .session, .dedicatedThread, .dedicatedSession: !pipelines.isEmpty
        }
    }

    private var prepared: (renderer: Renderer, library: PipelineLibrary?)? {
        switch preparation {
        case .ready(let renderer, let library): (renderer, library)
        default: nil
        }
    }

    private var drawableContext: EffectContext {
        let scale = metalLayer?.contentsScale ?? 1
        return context.withTime(context.time, pixelLength: 1 / scale)
    }

    private var mainCadence: EffectPass.Cadence {
        switch (scheduling, configuration.presentation) {
        case (.onDemand, _), (.onDemandPasses, _), (.session(.demand, _), _), (_, .onRequest): .demand
        case (.mainDisplayLink, _), (.session(.display, _), _), (.reflected, _): budget.isPaused ? .demand : .display
        case (.dedicatedThread, _), (.dedicatedSession, _), (.dedicatedPasses, _): .display
        }
    }

    private var desiredResidencyPolicy: ComputeEffectSession.ResidencyPolicy {
        switch (canSubmit, mainCadence, scheduling) {
        case (false, _, _): .dormant
        case (true, _, .dedicatedSession(_, _, .demand, _)), (true, _, .dedicatedPasses(_, _, _, .demand, _, _)): .onDemand
        case (true, .demand, .mainDisplayLink), (true, .demand, .onDemand), (true, .demand, .session), (true, .demand, .reflected), (true, .demand, .onDemandPasses): .onDemand
        case (true, _, _): budget.isPaused ? .dormant : .resident
        }
    }

    private func resolvedFrameRateRange() -> CAFrameRateRange {
        capabilities?.resolvedFrameRateRange(for: configuration, renderActivity: renderActivity, budget: budget)
            ?? configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
    }

    private func resolvedFrameLatency(cadence: EffectPass.Cadence) -> Float {
        capabilities?.resolvedFrameLatency(for: configuration, cadence: cadence) ?? Float(cadence == .demand || configuration.presentsWithTransaction ? 1 : configuration.ringDepth.rawValue)
    }

    private var nominalFrameInterval: TimeInterval? {
        let range = resolvedFrameRateRange()
        let rate = range.preferred ?? (range.maximum > 0 ? range.maximum : nil)
        return rate.flatMap { hz in hz > 0 ? 1.0 / Double(hz) : nil } ?? capabilities?.display.minimumRefreshInterval
    }

    private func refreshDisplayCapabilities(invalidatingDemand: Bool = false) {
        switch metalLayer?.device {
        case let device?:
            let next = SurfaceCapabilities(device: device, screen: unsafe window?.screen)
            switch capabilities {
            case next: updateDrawableSize()
            default:
                capabilities = next
                configureLayer()
            }
        case nil: updateDrawableSize()
        }
        syncScheduling(invalidatingDemand: invalidatingDemand)
    }

    private func publishStatus() {
        let next: MetalSurfaceStatus =
            switch (frameRing, lastPipelineError, preparation, canSubmit, capabilities) {
            case (nil, let error?, _, _, _): .unavailable(error)
            case (_, let error?, _, _, _): .faulted(error)
            case (_, nil, .pending, _, _): .preparing
            case (.some, nil, _, true, let resolved?): .active(resolved)
            case (.some, nil, _, false, _): .paused
            default: .idle
            }
        switch status {
        case next: ()
        default:
            status = next
            Task { @MainActor [weak self] in
                switch self {
                case let surface? where surface.status == next: surface.onStatusChange?(next)
                default: ()
                }
            }
        }
    }

    private func processDisplayTick(_ tick: SurfaceTick) {
        let cadence = mainCadence
        switch frameRing {
        case let ring?
        where canSubmit && recovery == nil && reflectedSubmission == nil && tick.extent == lastSubmittedSize && ring.inFlightCount < configuration.ringDepth.rawValue
            && requests.needsFrame(for: configuration.presentation) && clock.admits(tick, configuration: configuration) && (cadence == .demand ? pendingRedraw : circuitBreaker.shouldAttemptFrame()):
            switch cadence {
            case .demand:
                displayLink?.isPaused = true
                pendingRedraw = false
            case .display: ()
            }
            let (nextClock, context) = clock.advancing(to: tick, context: drawableContext, configuration: configuration, budget: budget, nominalInterval: nominalFrameInterval)
            do throws(RenderingError) {
                try tick.validate()
                switch (scheduling, prepared?.renderer) {
                case (.mainDisplayLink(let encoder), _), (.onDemand(let encoder), _):
                    let nextDrawable = { tick.drawable }
                    let gate = PresentationGate()
                    let ticket = try ring.trySubmit(drawable: nextDrawable, presentation: configuration.drawablePresentation, label: "Effects.MetalSurface") { graph throws(RenderingError) in
                        let encoding = EffectLibrary.$prepared.withValue(prepared?.library) {
                            Result { () throws(RenderingError) in try encoder(&graph, tick.drawable, tick.extent, tick.presentation, context, budget) }
                        }
                        try encoding.get()
                        try tick.validate()
                        gate.markCommitted()
                        presentationObserver()?(nil, tick.drawable, gate)
                    }
                    tick.present(ticket, transactionally: configuration.presentsWithTransaction)
                    finishSubmission(ticket, clock: nextClock, on: ring, tick: tick, presentation: configuration.presentation)
                case (.session(_, let encoder), _):
                    let session = try activeSession(for: ring)
                    let nextDrawable = { tick.drawable }
                    let gate = PresentationGate()
                    let ticket = try ring.trySubmit(drawable: nextDrawable, presentation: configuration.drawablePresentation, label: "Effects.MetalSurface") { graph throws(RenderingError) in
                        try session.useResidency(in: graph)
                        let encoding = EffectLibrary.$prepared.withValue(prepared?.library) {
                            Result { () throws(RenderingError) in try encoder(&graph, tick.drawable, tick.extent, tick.presentation, context, budget, session) }
                        }
                        try encoding.get()
                        try tick.validate()
                        gate.markCommitted()
                        presentationObserver()?(nil, tick.drawable, gate)
                    }
                    tick.present(ticket, transactionally: configuration.presentsWithTransaction)
                    finishSubmission(ticket, clock: nextClock, on: ring, tick: tick, presentation: configuration.presentation)
                case (.reflected(let bundle, let passes), let renderer?):
                    let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                    try submit(passes(frame), using: renderer, bundle: bundle, tick: tick, on: ring, clock: nextClock)
                case (.onDemandPasses(let state, let bundle, _, let passes), let renderer?):
                    let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                    try submit(passes(frame, state, context, budget), using: renderer, bundle: bundle, tick: tick, on: ring, clock: nextClock, state: state)
                default: ()
                }
            } catch { recordSubmissionFailure(error, on: ring) }
        default: ()
        }
    }

    private func activeSession(for ring: FrameRing) throws(RenderingError) -> ComputeEffectSession {
        switch computeSession {
        case let existing? where existing.device === ring.device: return existing
        default:
            let created = try ComputeEffectSession(ring: ring, residencyPolicy: desiredResidencyPolicy, label: "Effects.MetalSurface.Session")
            computeSession = created
            return created
        }
    }

    private func configureLayer() {
        switch metalLayer {
        case let layer?:
            let device = layer.device ?? layer.preferredDevice ?? MTLCreateSystemDefaultDevice()
            layer.device = device
            let resolvedCapabilities = device.map { SurfaceCapabilities(device: $0, screen: unsafe window?.screen) }
            capabilities = resolvedCapabilities
            let effectivePixels = resolvedCapabilities?.resolvedPixels(for: configuration.pixels) ?? configuration.pixels
            let isFocused = unsafe window?.isKeyWindow ?? true
            let dynamicRange =
                resolvedCapabilities?.preferredDynamicRange(for: configuration.pixels, preference: configuration.dynamicRangePreference, budget: budget, isFocused: isFocused)
                ?? (configuration.pixels.dynamicRange.isExtended ? .high : .standard)
            let headroom = resolvedCapabilities?.resolvedHeadroom(for: configuration.pixels, dynamicRange: dynamicRange) ?? CGFloat(effectivePixels.dynamicRange.effectiveHeadroom)
            layer.pixelFormat = effectivePixels.drawablePixelFormat
            layer.colorspace = effectivePixels.drawableColorSpace.cgColorSpace
            layer.wantsExtendedDynamicRangeContent = dynamicRange != .standard
            layer.preferredDynamicRange = dynamicRange.layerDynamicRange
            layer.contentsHeadroom = headroom
            layer.toneMapMode = dynamicRange == .standard ? .automatic : .ifSupported
            layer.presentsWithTransaction = configuration.presentsWithTransaction
            layer.framebufferOnly = configuration.drawableAccess == .renderAttachment
            layer.maximumDrawableCount = configuration.ringDepth.rawValue
            updateDrawableSize()
        case nil: ()
        }
    }

    private func mountDrawableLayer() {
        let drawableLayer = CAMetalLayer()
        switch configuration.contentsGravity {
        case let gravity?: drawableLayer.contentsGravity = gravity
        case nil: ()
        }
        metalLayer = drawableLayer
        configureLayer()
        switch drawableLayer.device {
        case let device?:
            do throws(RenderingError) {
                let ring = try FrameRing(device: device, depth: configuration.ringDepth, label: "Effects.MetalSurface")
                try ring.residency.attachLayer(drawableLayer, to: ring.commandQueue, owner: self, evictable: false)
                let session = try ComputeEffectSession(ring: ring, residencyPolicy: desiredResidencyPolicy, label: "Effects.MetalSurface.Session")
                layer?.addSublayer(drawableLayer)
                frameRing = ring
                computeSession = session
                pipelineError = nil
            } catch { pipelineError = error }
        case nil: pipelineError = .init(.metal4Unsupported)
        }
        publishStatus()
    }

    private func releaseDrawableLayer() {
        stopScheduling()
        resetPreparation()
        computeSession?.reset()
        computeSession?.detachFromRing()
        computeSession = nil
        metalLayer?.removeFromSuperlayer()
        metalLayer = nil
        frameRing = nil
        lastSubmittedSize = .zero
        requests.reset()
        presentationGeneration &+= 1
        switch (lastPresentation.take(), onPresentation) {
        case (.some, let notify?):
            Task { @MainActor [weak self] in
                switch self?.lastPresentation {
                case nil: notify(nil)
                case .some: ()
                }
            }
        case (nil, _), (_, nil): ()
        }
        publishStatus()
    }

    private enum DrawableResize {
        case resized
        case unchanged
    }

    @discardableResult private func updateDrawableSize() -> DrawableResize {
        let scale = unsafe window?.backingScaleFactor ?? 1.0
        let bounds = bounds
        let pixels = CGSize(width: (bounds.width * scale).rounded(.up), height: (bounds.height * scale).rounded(.up))
        switch (metalLayer, scale, pixels.width, pixels.height) {
        case (let layer?, CGFloat.leastNonzeroMagnitude...CGFloat.greatestFiniteMagnitude, 0...CGFloat.greatestFiniteMagnitude, 0...CGFloat.greatestFiniteMagnitude)
        where layer.frame != bounds || layer.contentsScale != scale || lastSubmittedSize != pixels:
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = bounds
            layer.contentsScale = scale
            layer.drawableSize = pixels
            CATransaction.commit()
            lastSubmittedSize = pixels
            return .resized
        default: return .unchanged
        }
    }

    private func syncScheduling(invalidatingDemand: Bool = false) {
        switch (metalLayer, budget.permitsShaders) {
        case (nil, true) where isAttachedToWindow: mountDrawableLayer()
        case (.some, false): releaseDrawableLayer()
        default: ()
        }
        switch (preparation, invalidatingDemand) {
        case (.failed, true): resetPreparation()
        default: ()
        }
        startPreparation()
        computeSession?.setResidencyPolicy(desiredResidencyPolicy)
        let range = resolvedFrameRateRange()
        switch scheduling {
        case .mainDisplayLink, .session, .reflected, .onDemand, .onDemandPasses:
            stopDedicatedRunner()
            switch (canSubmit, mainCadence) {
            case (false, _): stopMainDisplayLink()
            case (true, .demand):
                pendingRedraw = pendingRedraw || invalidatingDemand || displayLink == nil
                armDemandFrame()
            case (true, .display):
                pendingRedraw = false
                armDisplayLink(range: range, latency: resolvedFrameLatency(cadence: .display))
            }
        case .dedicatedThread(let stackSize, let state, let encoder):
            stopMainDisplayLink()
            syncDedicatedRunner(stackSize: stackSize, state: state, program: .direct(encoder), frameRateRange: range, cadence: .display, invalidatingFrame: invalidatingDemand)
        case .dedicatedSession(let stackSize, let state, let cadence, let encoder):
            stopMainDisplayLink()
            syncDedicatedRunner(stackSize: stackSize, state: state, program: .session(encoder), frameRateRange: range, cadence: cadence, invalidatingFrame: invalidatingDemand)
        case .dedicatedPasses(let stackSize, let state, let bundle, let cadence, _, let passes):
            stopMainDisplayLink()
            switch prepared?.renderer {
            case let renderer?:
                syncDedicatedRunner(stackSize: stackSize, state: state, program: .passes(renderer, bundle, passes), frameRateRange: range, cadence: cadence, invalidatingFrame: invalidatingDemand)
            case nil: stopDedicatedRunner()
            }
        }
        publishStatus()
    }

    private func startPreparation() {
        switch (needsPreparation, preparation, frameRing, metalLayer?.pixelFormat) {
        case (true, nil, let ring?, let format?):
            let pipelines = pipelines
            preparation = .pending(
                Task { @MainActor [weak self, device = ring.device] in
                    let result = await Result { () async throws(RenderingError) in try await EffectLibrary.prepare(pipelines, device: device, format: format) }
                    switch (self, Task.isCancelled, result) {
                    case (let surface?, false, .success(let prepared)):
                        surface.preparation = .ready(renderer: prepared.renderer, library: prepared.library)
                        surface.syncScheduling()
                    case (let surface?, false, .failure(let error)):
                        surface.preparation = .failed(error)
                        surface.publishStatus()
                    default: ()
                    }
                })
        default: ()
        }
    }

    private func resetPreparation() {
        switch preparation.take() {
        case .pending(let task): task.cancel()
        default: ()
        }
    }

    private func armDemandFrame() {
        switch (mainCadence, frameRing) {
        case (.demand, let ring?)
        where pendingRedraw && requests.needsFrame(for: configuration.presentation) && canSubmit && ring.inFlightCount < configuration.ringDepth.rawValue && reflectedSubmission == nil
            && recovery == nil:
            armDisplayLink(range: resolvedFrameRateRange(), latency: resolvedFrameLatency(cadence: .demand))
        case (.demand, _): displayLink?.isPaused = true
        default: ()
        }
    }

    private func armDisplayLink(range: CAFrameRateRange, latency: Float) {
        switch (displayLink, metalLayer) {
        case (let link?, _):
            link.preferredFrameRateRange = range
            link.preferredFrameLatency = latency
            link.isPaused = false
        case (nil, let layer?):
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            link.preferredFrameRateRange = range
            link.preferredFrameLatency = latency
            link.add(to: .main, forMode: .common)
            displayLink = link
        case (nil, nil): ()
        }
    }

    private func syncDedicatedRunner(
        stackSize: Int, state: State, program: BackgroundRenderSnapshot<State>.Program, frameRateRange: CAFrameRateRange, cadence: EffectPass.Cadence, invalidatingFrame: Bool
    ) {
        let stackSize = max(MetalSurfaceRenderThread.minimumStackSize, stackSize)
        switch dedicated {
        case let active? where active.stackSize != stackSize: stopDedicatedRunner()
        default: ()
        }
        let snapshot = BackgroundRenderSnapshot(
            state: state, context: drawableContext, budget: budget, renderActivity: renderActivity, configuration: configuration, visibleExtent: canSubmit ? lastSubmittedSize : nil,
            preparedLibrary: prepared?.library, cadence: cadence, nominalInterval: nominalFrameInterval, program: program, observePresentation: presentationObserver())
        let latency = resolvedFrameLatency(cadence: cadence)
        let playback: DedicatedDisplayLinkRunner.Playback = snapshot.isActive ? .playing(range: frameRateRange, latency: latency) : .paused
        switch (dedicated, metalLayer, frameRing, playback) {
        case (let active?, _, _, _):
            let needsFrame = active.delegate.update(snapshot, invalidatingFrame: invalidatingFrame)
            active.runner.update(needsFrame ? playback : .paused)
        case (nil, let layer?, let ring?, .playing):
            do throws(RenderingError) {
                let session = try activeSession(for: ring)
                let handler = BackgroundRenderDelegate(snapshot: snapshot, frameRing: ring, session: session, requests: requests)
                let link = CAMetalDisplayLink(metalLayer: layer)
                link.delegate = handler
                let runner = DedicatedDisplayLinkRunner(stackSize: stackSize, displayLink: link)
                dedicated = (handler, runner, stackSize)
                runner.update(playback)
            } catch { pipelineError = error }
        default: ()
        }
    }

    private func stopScheduling() {
        stopMainDisplayLink()
        stopDedicatedRunner()
        computeSession?.endResidency()
    }

    private func stopMainDisplayLink() {
        generation &+= 1
        clock = clock.paused
        reflectedSubmission?.cancel()
        reflectedSubmission = nil
        recovery?.cancel()
        recovery = nil
        completionTasks.values.forEach { task in task.cancel() }
        completionTasks.removeAll(keepingCapacity: true)
        pendingRedraw = false
        switch displayLink.take() {
        case let link?: link.invalidate()
        case nil: ()
        }
    }

    private func stopDedicatedRunner() {
        switch dedicated.take() {
        case let active?:
            active.delegate.stop()
            active.runner.update(.stopped)
        case nil: ()
        }
    }

    // --- [PRESENTATION]

    private func presentationObserver() -> (@Sendable (State?, any CAMetalDrawable, PresentationGate) -> Void)? {
        let origin = presentationGeneration
        let presentation = configuration.presentation
        switch (scheduling, onPresentation, presentation) {
        case (.onDemand, _, _), (.onDemandPasses, _, _), (.session(.demand, _), _, _), (.dedicatedSession(_, _, .demand, _), _, _), (.dedicatedPasses(_, _, _, .demand, _, _), _, _), (_, .some, _),
            (_, _, .onRequest):
            return { @Sendable [weak self] state, drawable, gate in
                drawable.addPresentedHandler { [weak self] presented in
                    let timestamp = presented.presentedTime
                    let order = (timestamp, presented.drawableID)
                    let committed = gate.isCommitted
                    Task { @MainActor [weak self] in
                        switch (self, timestamp) {
                        case (let surface?, 0) where committed && surface.presentationGeneration == origin && surface.lastPresentation.map({ $0.order.1 < order.1 }) != false:
                            switch surface.configuration.presentation {
                            case .immediate, .afterMinimumDuration:
                                switch (surface.dedicated, surface.budget.isPaused, surface.configuration.emptyFrame) {
                                case (.some, true, .clear): surface.syncScheduling(invalidatingDemand: true)
                                default: surface.requestRedraw()
                                }
                            case .onRequest where surface.configuration.presentation == presentation:
                                surface.requests.record(false, drawableID: order.1, for: presentation)
                                surface.syncScheduling(invalidatingDemand: true)
                            case .onRequest: ()
                            }
                        case (let surface?, let time) where time > 0 && time.isFinite && surface.presentationGeneration == origin && surface.lastPresentation.map({ $0.order < order }) != false:
                            let previous = surface.lastPresentation?.state
                            surface.lastPresentation = (order, state)
                            switch (previous, state) {
                            case (_, nil): ()
                            case (let previous?, _) where previous == state: ()
                            case (_, let state?): surface.onPresentation?(state)
                            }
                        default: ()
                        }
                    }
                }
            }
        default: return nil
        }
    }

    // --- [SUBMISSION]

    private func submit(_ passes: [Pass], using renderer: Renderer, bundle: Bundle?, tick: SurfaceTick, on ring: FrameRing, clock: SurfaceRenderClock, state: State? = nil) throws(RenderingError) {
        let presentation = configuration.presentation
        let drawablePresentation = configuration.drawablePresentation
        let transactionally = configuration.presentsWithTransaction
        let gate = PresentationGate()
        switch (passes.first, configuration.emptyFrame) {
        case (nil, .skip): ()
        case (nil, .clear):
            let ticket = try tick.clear(
                on: ring, presentation: drawablePresentation, validate: tick.validate,
                observePresentation: { [self] in
                    gate.markCommitted()
                    presentationObserver()?(state, tick.drawable, gate)
                })
            tick.present(ticket, transactionally: transactionally)
            finishSubmission(ticket, clock: clock, on: ring, tick: tick, presentation: presentation)
        case (.some, _):
            let generation = generation
            presentationObserver()?(state, tick.drawable, gate)
            reflectedSubmission = Task { @MainActor [weak self] in
                let result = await Result { () async throws(RenderingError) in
                    try await renderer.submit(passes, on: ring, bundle: bundle, drawable: tick.drawable, presentation: drawablePresentation, label: "Effects.MetalSurface", validate: tick.validate)
                }
                switch self {
                case let surface? where surface.generation == generation:
                    surface.reflectedSubmission = nil
                    switch result {
                    case .success(let ticket) where !transactionally || !Task.isCancelled:
                        gate.markCommitted()
                        tick.present(ticket, transactionally: transactionally)
                        surface.finishSubmission(ticket, clock: clock, on: ring, tick: tick, presentation: presentation)
                    case .success: surface.recordSubmissionFailure(.init(.cancelled), on: ring)
                    case .failure(let error): surface.recordSubmissionFailure(error, on: ring)
                    }
                    surface.armDemandFrame()
                default: ()
                }
            }
        }
    }

    private func finishSubmission(_ ticket: GPUSubmission?, clock: SurfaceRenderClock, on ring: FrameRing, tick: SurfaceTick, presentation: MetalSurfaceConfiguration.Presentation) {
        switch ticket {
        case let ticket?:
            let submissionID = ticket.id
            let drawableID = tick.drawable.drawableID
            let available = tick.gpuTime
            requests.record(true, drawableID: drawableID, for: presentation)
            self.clock = clock
            let generation = generation
            completionTasks[submissionID] = Task { @MainActor [weak self] in
                let result = await Result { () async throws(RenderingError) in try await ticket.completion() }
                switch self {
                case let surface? where surface.frameRing === ring:
                    surface.completionTasks.removeValue(forKey: submissionID)
                    switch result {
                    case .failure: surface.requests.record(false, drawableID: drawableID, for: presentation)
                    case .success: ()
                    }
                    switch surface.generation {
                    case generation: surface.recordResult(result, on: ring, available: available)
                    default: ()
                    }
                    surface.armDemandFrame()
                default: ()
                }
            }
        case nil:
            pendingRedraw = mainCadence == .demand
            armDemandFrame()
        }
    }

    private func recordSubmissionFailure(_ error: RenderingError, on ring: FrameRing) {
        switch error.reason {
        case .cancelled:
            pendingRedraw = mainCadence == .demand
            armDemandFrame()
        default: recordResult(.failure(error), on: ring)
        }
    }

    private func recordResult(_ result: Result<GPUCommitMetrics, RenderingError>, on ring: FrameRing, available: TimeInterval? = nil) {
        switch result {
        case .success(let metrics):
            pipelineError = nil
            circuitBreaker.recordCommitDuration(max(0, metrics.gpuEndTime - metrics.gpuStartTime), available: available)
        case .failure(let error) where error.reason != .cancelled:
            pipelineError = error
            circuitBreaker.recordCommitDuration(configuration.frameBudgetSeconds + 1)
            switch (ring.faultedSubmissionID, recovery) {
            case (.some, nil):
                let generation = generation
                recovery = Task { @MainActor [weak self] in
                    let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                    switch self {
                    case let surface? where surface.generation == generation:
                        surface.recovery = nil
                        switch result {
                        case .success:
                            surface.circuitBreaker.reset()
                            surface.syncScheduling(invalidatingDemand: true)
                        case .failure(let error):
                            surface.pipelineError = error
                            surface.publishStatus()
                        }
                    default: ()
                    }
                }
            default: ()
            }
        case .failure: ()
        }
        publishStatus()
    }
}

extension MetalSurfaceView where State == EmptySurfaceState {
    public convenience init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), context: EffectContext = .idle, budget: EffectBudget = .full, renderActivity: RenderActivity = .active,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void
    ) { self.init(scheduling: .mainDisplayLink(encoder: encoder), configuration: configuration, context: context, budget: budget, renderActivity: renderActivity) }

    public func update(
        configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void
    ) { update(configuration: configuration, context: context, budget: budget, renderActivity: renderActivity, scheduling: .mainDisplayLink(encoder: encoder)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalSurface<State: Equatable & Sendable>: View {
    @SwiftUI.State private var isInView = true
    private let host: MetalSurfaceHost<State>

    public init(
        scheduling: MetalSurfaceScheduling<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), authoredColors: Set<Color> = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        onPresentation: (@MainActor @Sendable (State?) -> Void)? = nil, onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)? = nil
    ) {
        host = MetalSurfaceHost(configuration: configuration, scheduling: scheduling, authoredColors: authoredColors, pipelines: pipelines, onPresentation: onPresentation, statusHandler: onStatusChange)
    }

    private init(host: MetalSurfaceHost<State>) { self.host = host }

    public var body: some View {
        host.renderActivity(isInView ? .active : .paused).onGeometryChange(for: Bool.self) { proxy in
            proxy.bounds(of: .scrollView).map { viewport in viewport.intersects(CGRect(origin: .zero, size: proxy.size)) } ?? true
        } action: { shown in
            isInView = shown
        }
    }

    public func onStatusChange(_ handler: @escaping @MainActor @Sendable (MetalSurfaceStatus) -> Void) -> Self {
        let existing = host.statusHandler
        let combined: @MainActor @Sendable (MetalSurfaceStatus) -> Void = { next in
            existing?(next)
            handler(next)
        }
        return Self(host: host.onStatusChange(combined))
    }

    public func fallback<Fallback: View>(
        when predicate: @escaping @Sendable (MetalSurfaceStatus) -> Bool = { status in
            switch status {
            case .unavailable: true
            case .idle, .preparing, .active, .paused, .faulted: false
            }
        }, @ViewBuilder _ content: @escaping (MetalSurfaceStatus) -> Fallback
    ) -> some View { MetalSurfaceFallbackView(surface: self, showsFallback: predicate, fallback: content) }
}

private struct MetalSurfaceFallbackView<State: Equatable & Sendable, Fallback: View>: View {
    @SwiftUI.State private var status: MetalSurfaceStatus = .idle
    let surface: MetalSurface<State>
    let showsFallback: @Sendable (MetalSurfaceStatus) -> Bool
    let fallback: (MetalSurfaceStatus) -> Fallback

    var body: some View {
        ZStack {
            surface.onStatusChange { next in status = next }
            if showsFallback(status) { fallback(status) }
        }
    }
}

private struct MetalSurfaceHost<State: Equatable & Sendable>: NSViewRepresentable {
    var policy = EffectPolicy()
    let configuration: MetalSurfaceConfiguration
    let scheduling: MetalSurfaceScheduling<State>
    let authoredColors: Set<Color>
    let pipelines: Set<EffectLibrary.Pipeline>
    let onPresentation: (@MainActor @Sendable (State?) -> Void)?
    var statusHandler: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?

    func onStatusChange(_ handler: @escaping @MainActor @Sendable (MetalSurfaceStatus) -> Void) -> Self {
        var copy = self
        copy.statusHandler = handler
        return copy
    }

    func makeNSView(context: Context) -> MetalSurfaceView<State> {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, authoredColors: authoredColors)
        let surface = MetalSurfaceView(scheduling: scheduling, configuration: configuration, context: effectContext, budget: policy.budget, renderActivity: policy.activity, pipelines: pipelines)
        surface.onPresentation = onPresentation
        surface.onStatusChange = statusHandler
        Task { @MainActor [weak surface] in
            switch surface {
            case let view?: view.onStatusChange?(view.status)
            case nil: ()
            }
        }
        return surface
    }

    func updateNSView(_ nsView: MetalSurfaceView<State>, context: Context) {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, authoredColors: authoredColors)
        nsView.onPresentation = onPresentation
        nsView.onStatusChange = statusHandler
        nsView.update(configuration: configuration, context: effectContext, budget: policy.budget, renderActivity: policy.activity, scheduling: scheduling, pipelines: pipelines)
    }

    static func dismantleNSView(_ nsView: MetalSurfaceView<State>, coordinator _: ()) { nsView.tearDown() }
}

extension MetalSurface where State == EmptySurfaceState {
    public init(
        bundle: Bundle? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), @PassBuilder passes: @escaping @MainActor @Sendable (Frame) throws(RenderingError) -> [Pass]
    ) { self.init(scheduling: .reflected(bundle: bundle, passes: passes), configuration: configuration) }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [],
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void
    ) {
        let scheduling: MetalSurfaceScheduling<State> =
            switch cadence {
            case .display: .mainDisplayLink(encoder: encoder)
            case .demand: .onDemand(encoder: encoder)
            }
        self.init(scheduling: scheduling, configuration: configuration, pipelines: pipelines)
    }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [],
        sessionEncoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void
    ) { self.init(scheduling: .session(cadence: cadence, encoder: sessionEncoder), configuration: configuration, pipelines: pipelines) }
}
