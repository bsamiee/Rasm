public import Interface
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Encoding
public import Foundation
public import Rendering
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import QuartzCore
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalSurfaceRenderThread: Sendable {
    public static let defaultStackSize = 8 * 1024 * 1024
    public static let minimumStackSize = 512 * 1024
}

public struct EmptySurfaceState: Equatable, Hashable, Sendable { public init() {} }

public enum MetalSurfaceScheduling<State: Equatable & Sendable>: Sendable {
    case mainDisplayLink(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void)
    case onDemand(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void)
    case reflected(bundle: Bundle?, passes: @MainActor @Sendable (Frame) throws(DomainError<MetalPipelineReason>) -> [Pass])
    case onDemandPasses(state: State, bundle: Bundle?, passes: @MainActor @Sendable (Frame, State, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> [Pass])
    case dedicatedThread(
        stackSize: Int = MetalSurfaceRenderThread.defaultStackSize, state: State,
        encoder: @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void)
    case dedicatedPasses(
        stackSize: Int = MetalSurfaceRenderThread.defaultStackSize, state: State, bundle: Bundle?,
        passes: @Sendable (Frame, State, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> [Pass])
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
        default: break
        }
    }

    public mutating func reset() {
        consecutiveOverruns = 0
        phase = .closed
    }
}

public struct MetalSurfaceConfiguration: Equatable, Sendable {
    public enum DrawableAccess: Sendable { case renderAttachment, shaderReadWrite }

    public var pixels: PixelContract
    public var preferredMinimumFrameRate: Float
    public var preferredMaximumFrameRate: Float
    public var preferredFrameRate: Float
    public var presentsWithTransaction: Bool
    public var ringDepth: RingDepth
    public var presentation: DrawablePresentation
    public var frameBudgetSeconds: TimeInterval
    public var drawableAccess: DrawableAccess
    package var contentsGravity: CALayerContentsGravity?

    public init(
        pixels: PixelContract = .edr, preferredMinimumFrameRate: Float = 0, preferredMaximumFrameRate: Float = 0, preferredFrameRate: Float = 0, presentsWithTransaction: Bool = false,
        ringDepth: RingDepth = .triple, presentation: DrawablePresentation = .immediate, frameBudgetSeconds: TimeInterval = 1.0 / 60.0, drawableAccess: DrawableAccess = .shaderReadWrite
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
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pixels == rhs.pixels && lhs.preferredMinimumFrameRate == rhs.preferredMinimumFrameRate && lhs.preferredMaximumFrameRate == rhs.preferredMaximumFrameRate
            && lhs.preferredFrameRate == rhs.preferredFrameRate && lhs.presentsWithTransaction == rhs.presentsWithTransaction && lhs.ringDepth == rhs.ringDepth
            && presentationEquals(lhs.presentation, rhs.presentation) && lhs.frameBudgetSeconds == rhs.frameBudgetSeconds && lhs.drawableAccess == rhs.drawableAccess
            && lhs.contentsGravity == rhs.contentsGravity
    }

    private static func presentationEquals(_ lhs: DrawablePresentation, _ rhs: DrawablePresentation) -> Bool {
        switch (lhs, rhs) {
        case (.immediate, .immediate), (.manual, .manual): true
        case (.afterMinimumDuration(let a), .afterMinimumDuration(let b)): a == b
        default: false
        }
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

    fileprivate var attachmentColorSpace: PixelColorSpace {
        switch (pixels.drawablePixelFormat.appliesSRGBTransfer, pixels.drawableColorSpace) {
        case (true, .displayP3), (true, .extendedLinearDisplayP3): .extendedLinearDisplayP3
        case (true, _): .extendedLinearSRGB
        case (false, let space): space
        }
    }

    func resolvedFrameRateRange(renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        let activeLimit: Float? =
            switch renderActivity {
            case .active, .paused: nil
            case .throttled(let hz): Float(max(1, hz))
            }
        let range = frameRateRange
        let budgetLimit = budget.effectiveHz.flatMap { $0 > 0 ? Float($0) : nil }
        let presentationLimit = Float(1 / minimumPresentationInterval)
        let cap = [activeLimit, budgetLimit, range.maximum > 0 ? range.maximum : nil, presentationLimit.isFinite ? presentationLimit : nil].compactMap(\.self).min()
        return cap.map { maximum in
            let minimum = min(range.minimum, maximum)
            let preferred = range.preferred.map { min(max($0, minimum), maximum) } ?? maximum
            return CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: preferred)
        } ?? .default
    }

    fileprivate var displayLinkPresentation: DrawablePresentation {
        switch presentation {
        case .immediate, .afterMinimumDuration: .immediate
        case .manual: .manual
        }
    }

    fileprivate var minimumPresentationInterval: TimeInterval {
        switch presentation {
        case .afterMinimumDuration(let duration) where duration.isFinite: max(0, duration)
        case .immediate, .manual, .afterMinimumDuration: 0
        }
    }
}

private struct SurfaceRenderClock {
    private var elapsed: Double = 0
    private var previousPresentation: Double?
    private var lastSubmission: Double?

    mutating func pause() { previousPresentation = nil }

    func admits(_ tick: SurfaceTick, configuration: MetalSurfaceConfiguration) -> Bool { lastSubmission.map { tick.presentation - $0 >= configuration.minimumPresentationInterval } ?? true }

    func advancing(to tick: SurfaceTick, context: EffectContext, configuration: MetalSurfaceConfiguration, budget: EffectBudget) -> (clock: Self, context: EffectContext) {
        let step = budget.isPaused ? 0 : previousPresentation.map { max(0, tick.presentation - $0) } ?? 0
        var clock = self
        clock.elapsed += step
        clock.previousPresentation = budget.isPaused ? nil : tick.presentation
        clock.lastSubmission = tick.presentation
        let timing = EffectContext.FrameTiming(presentationTimestamp: tick.presentation, submissionDeadline: tick.deadline, elapsed: step)
        return (clock, context.withTime(clock.elapsed, destination: configuration.attachmentColorSpace, frameTiming: timing))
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

    func validate() throws(DomainError<MetalPipelineReason>) {
        switch deadline - CACurrentMediaTime() {
        case 0... where !Task.isCancelled: ()
        default: throw .init(subject: "Effects.MetalSurface", reason: .cancelled)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct BackgroundRenderSnapshot<State: Equatable & Sendable>: Sendable {
    enum Program: Sendable {
        case direct(@Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void)
        case passes(Bundle?, @Sendable (Frame, State, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> [Pass])
    }

    var state: State
    var context: EffectContext
    var budget: EffectBudget
    var renderActivity: RenderActivity
    var configuration: MetalSurfaceConfiguration
    var visibleExtent: CGSize?
    var program: Program
    var observePresentation: (@Sendable (State, any CAMetalDrawable) -> Void)?

    var isActive: Bool { visibleExtent != nil && !renderActivity.isPaused && budget.permitsShaders }
}

private final class BackgroundRenderDelegate<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    let frameRing: FrameRing
    private struct Lifecycle: Sendable {
        var snapshot: BackgroundRenderSnapshot<State>
        var clock = SurfaceRenderClock()
        var generation: UInt64 = 0
        var revision: UInt64 = 0
        var submittedRevision: UInt64?
        var isPreparing = false
        var preparation: Task<Void, Never>?

        mutating func invalidate() -> Task<Void, Never>? {
            clock.pause()
            generation &+= 1
            isPreparing = false
            return preparation.take()
        }
    }

    private let circuitBreaker: Mutex<GPUCircuitBreaker>
    private let lifecycle: Mutex<Lifecycle>
    private let failures = Mutex<(error: DomainError<MetalPipelineReason>?, recovering: Bool)>((nil, false))

    init(snapshot: BackgroundRenderSnapshot<State>, frameRing: FrameRing) {
        self.frameRing = frameRing
        self.lifecycle = Mutex(Lifecycle(snapshot: snapshot))
        self.circuitBreaker = Mutex(GPUCircuitBreaker(frameBudgetSeconds: snapshot.configuration.frameBudgetSeconds))
        super.init()
    }

    func updateBudget(_ seconds: TimeInterval) { circuitBreaker.withLock { $0 = GPUCircuitBreaker(frameBudgetSeconds: seconds) } }

    var currentCircuitBreaker: GPUCircuitBreaker { circuitBreaker.withLock { $0 } }
    var lastError: DomainError<MetalPipelineReason>? { failures.withLock { $0.error } }

    func update(_ snapshot: BackgroundRenderSnapshot<State>) {
        let outdated = lifecycle.withLock { current in
            let previous = current.snapshot
            current.revision &+= 1
            current.snapshot = snapshot
            return previous.visibleExtent != snapshot.visibleExtent || (snapshot.budget.isPaused && !previous.budget.isPaused) || !snapshot.isActive ? current.invalidate() : nil
        }
        outdated?.cancel()
    }

    func stop() {
        let outdated = lifecycle.withLock { current in
            current.snapshot.visibleExtent = nil
            return current.invalidate()
        }
        outdated?.cancel()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let tick = SurfaceTick(update)
        let (active, generation, revision, clock, staticFrameSubmitted) = lifecycle.withLock { current in
            (current.snapshot, current.generation, current.revision, current.clock, current.snapshot.budget.isPaused && current.revision == current.submittedRevision)
        }
        let room = frameRing.inFlightCount < active.configuration.ringDepth.rawValue
        switch (active.visibleExtent, staticFrameSubmitted) {
        case (_, true): link.isPaused = true
        case let (size?, false)
        where active.isActive && size == tick.extent && room && clock.admits(tick, configuration: active.configuration) && !failures.withLock(\.recovering)
            && reservePreparation(generation, paused: active.budget.isPaused):
            let (nextClock, context) = clock.advancing(to: tick, context: active.context, configuration: active.configuration, budget: active.budget)
            do throws(DomainError<MetalPipelineReason>) {
                try tick.validate()
                switch active.program {
                case .direct(let encode):
                    defer { finishPreparation(generation) }
                    let ticket = try frameRing.trySubmit(drawable: { tick.drawable }, presentation: active.configuration.displayLinkPresentation, label: "Effects.MetalSurface.Dedicated") {
                        graph throws(DomainError<MetalPipelineReason>) in
                        try validate(tick, generation: generation)
                        try encode(&graph, tick.drawable, tick.extent, tick.presentation, active.state, context, active.budget)
                        try validate(tick, generation: generation)
                        active.observePresentation?(active.state, tick.drawable)
                    }
                    commit(ticket, clock: nextClock, generation: generation, revision: revision, available: tick.gpuTime)
                case .passes(let bundle, let make):
                    let renderer = try Renderer.shared(for: frameRing.device)
                    let target = renderer.frame(for: tick.drawable.texture, at: context.time, on: frameRing)
                    let passes = try make(target, active.state, context, active.budget)
                    submit(passes, using: renderer, bundle: bundle, tick: tick, active: active, clock: nextClock, generation: generation, revision: revision)
                }
            } catch {
                finishPreparation(generation)
                recordFailure(error, budget: active.configuration.frameBudgetSeconds)
            }
        default: break
        }
    }

    private func reservePreparation(_ generation: UInt64, paused: Bool) -> Bool {
        lifecycle.withLock { current in
            switch (current.generation, current.isPreparing) {
            case (generation, false):
                let attempt = paused || circuitBreaker.withLock { $0.shouldAttemptFrame() }
                current.isPreparing = attempt
                return attempt
            default: return false
            }
        }
    }

    private func submit(
        _ passes: [Pass], using renderer: Renderer, bundle: Bundle?, tick: SurfaceTick, active: BackgroundRenderSnapshot<State>, clock: SurfaceRenderClock, generation: UInt64, revision: UInt64
    ) {
        switch passes.first {
        case nil:
            lifecycle.withLock { current in
                switch current.generation {
                case generation:
                    current.isPreparing = false
                    current.submittedRevision = revision
                default: break
                }
            }
        case .some:
            lifecycle.withLock { current in
                switch current.generation {
                case generation:
                    current.preparation = Task { [weak self, frameRing] in
                        defer { self?.finishPreparation(generation) }
                        do throws(DomainError<MetalPipelineReason>) {
                            active.observePresentation?(active.state, tick.drawable)
                            let ticket = try await renderer.submit(
                                passes, on: frameRing, bundle: bundle, drawable: tick.drawable, presentation: active.configuration.displayLinkPresentation, label: "Effects.MetalSurface.Dedicated",
                                validate: { [weak self] () throws(DomainError<MetalPipelineReason>) in
                                    switch self {
                                    case let owner?: try owner.validate(tick, generation: generation)
                                    case nil: throw .init(subject: "Effects.MetalSurface.Dedicated", reason: .cancelled)
                                    }
                                })
                            self?.commit(ticket, clock: clock, generation: generation, revision: revision, available: tick.gpuTime)
                        } catch { self?.recordFailure(error, budget: active.configuration.frameBudgetSeconds) }
                    }
                default: break
                }
            }
        }
    }

    private func validate(_ tick: SurfaceTick, generation: UInt64) throws(DomainError<MetalPipelineReason>) {
        switch lifecycle.withLock(\.generation) {
        case generation: try tick.validate()
        default: throw .init(subject: "Effects.MetalSurface.Dedicated", reason: .cancelled)
        }
    }

    private func finishPreparation(_ generation: UInt64) {
        lifecycle.withLock { current in
            switch current.generation {
            case generation:
                current.isPreparing = false
                current.preparation = nil
            default: break
            }
        }
    }

    private func commit(_ ticket: GPUSubmission?, clock: SurfaceRenderClock, generation: UInt64, revision: UInt64, available: TimeInterval) {
        switch ticket {
        case let ticket?:
            lifecycle.withLock { current in
                switch current.generation {
                case generation:
                    current.clock = clock
                    current.submittedRevision = revision
                default: break
                }
            }
            Task { [weak self] in
                let result = await Result { () async throws(DomainError<MetalPipelineReason>) in try await ticket.completion() }
                self?.finish(result, generation: generation, available: available)
            }
        case nil: break
        }
    }

    private func finish(_ result: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>, generation: UInt64, available: TimeInterval) {
        switch (lifecycle.withLock(\.generation), result) {
        case (generation, .success(let metrics)):
            failures.withLock { $0.error = nil }
            circuitBreaker.withLock { $0.recordCommitDuration(max(0, metrics.gpuEndTime - metrics.gpuStartTime), available: available) }
        case (_, .failure(let error)): recordFailure(error, budget: currentCircuitBreaker.frameBudgetSeconds)
        case (_, .success): break
        }
    }

    private func recordFailure(_ error: DomainError<MetalPipelineReason>, budget: TimeInterval) {
        switch error.reason {
        case .cancelled: break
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
                Task { [self] in
                    defer { failures.withLock { $0.recovering = false } }
                    do throws(DomainError<MetalPipelineReason>) {
                        try await ring.recoverFromFault()
                        circuitBreaker.withLock { $0.reset() }
                    } catch { failures.withLock { $0.error = error } }
                }
            case nil: break
            }
        }
    }
}

private final class DedicatedDisplayLinkRunner: Thread {
    enum Playback: Sendable {
        case playing(CAFrameRateRange)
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
        let wakeup = state.withLock { current in
            current.playback = playback
            return current.wakeup
        }
        switch wakeup {
        case let (loop, source)?:
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(loop)
        case nil: break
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
            case nil: break
            }
        }
        switch (CFRunLoopGetCurrent(), unsafe CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext)) {
        case let (loop?, source?):
            CFRunLoopAddSource(loop, source, CFRunLoopMode.commonModes)
            displayLink.add(to: .current, forMode: .common)
            state.withLock { $0.wakeup = (loop, source) }
            displayLink.isPaused = true
            CFRunLoopSourceSignal(source)
            CFRunLoopRun()
            state.withLock { $0.wakeup = nil }
            displayLink.invalidate()
            CFRunLoopSourceInvalidate(source)
        default: displayLink.invalidate()
        }
    }

    private func applyPlayback(in loop: CFRunLoop) {
        switch state.withLock(\.playback) {
        case .playing(let range):
            displayLink.preferredFrameRateRange = range
            displayLink.isPaused = false
        case .paused: displayLink.isPaused = true
        case .stopped: CFRunLoopStop(loop)
        }
    }
}

@MainActor public final class MetalSurfaceView<State: Equatable & Sendable>: NSView, CAMetalDisplayLinkDelegate {
    // --- [STATE]

    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var renderActivity: RenderActivity
    private var scheduling: MetalSurfaceScheduling<State>
    private var frameRing: FrameRing?
    private var displayLink: CAMetalDisplayLink?
    private var windowVisibility: NotificationCenter.ObservationToken?
    private var dedicated: (delegate: BackgroundRenderDelegate<State>, runner: DedicatedDisplayLinkRunner, stackSize: Int)?
    private var reflectedSubmission: Task<Void, Never>?
    private var pendingRedraw = false
    private var generation: UInt64 = 0
    private var clock = SurfaceRenderClock()
    private var recovery: Task<Void, Never>?
    private var circuitBreaker: GPUCircuitBreaker
    private var lastSubmittedSize: CGSize = .zero
    private var pipelineError: DomainError<MetalPipelineReason>?
    private var presentationGeneration: UInt64 = 0
    private var lastPresentation: (order: (CFTimeInterval, Int), state: State)?
    fileprivate var onPresentation: (@MainActor @Sendable (State?) -> Void)?
    public private(set) var metalLayer: CAMetalLayer?
    public var lastPipelineError: DomainError<MetalPipelineReason>? {
        switch dedicated {
        case let active?: active.delegate.lastError
        case nil: pipelineError
        }
    }

    public var currentCircuitBreaker: GPUCircuitBreaker { dedicated?.delegate.currentCircuitBreaker ?? circuitBreaker }

    // --- [INITIALIZATION]

    public init(
        scheduling: MetalSurfaceScheduling<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), context: EffectContext = .idle, budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active
    ) {
        self.configuration = configuration
        self.context = context
        self.budget = budget
        self.renderActivity = renderActivity
        self.scheduling = scheduling
        self.circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        mountDrawableLayer()
    }

    @available(*, unavailable) public required init?(coder _: NSCoder) { fatalError("init(coder:) is unavailable") }

    isolated deinit {
        onPresentation = nil
        tearDown()
    }

    // --- [LIFECYCLE]

    public func update(configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity, scheduling: MetalSurfaceScheduling<State>) {
        let needsLayerUpdate = self.configuration != configuration
        let drawableChanged =
            self.configuration.pixels != configuration.pixels || self.configuration.ringDepth != configuration.ringDepth || self.configuration.drawableAccess != configuration.drawableAccess
            || self.configuration.contentsGravity != configuration.contentsGravity
        let previousBudgetSeconds = self.configuration.frameBudgetSeconds
        let schedulingChanged =
            switch (self.scheduling, scheduling) {
            case (.mainDisplayLink, .mainDisplayLink), (.onDemand, .onDemand), (.dedicatedThread, .dedicatedThread), (.reflected, .reflected), (.onDemandPasses, .onDemandPasses),
                (.dedicatedPasses, .dedicatedPasses):
                false
            default: true
            }
        self.configuration = configuration
        self.context = context
        switch budget {
        case .paused, .reduced, .still, .minimal: clock.pause()
        case .full, .balanced: break
        }
        self.budget = budget
        self.renderActivity = renderActivity
        self.scheduling = scheduling

        switch configuration.frameBudgetSeconds {
        case previousBudgetSeconds: break
        default:
            circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
            dedicated?.delegate.updateBudget(configuration.frameBudgetSeconds)
        }
        switch (drawableChanged, needsLayerUpdate || schedulingChanged) {
        case (true, _): releaseDrawableLayer()
        case (false, true):
            stopScheduling()
            configureLayer()
        case (false, false): break
        }
        syncScheduling()
    }

    public func requestRedraw() {
        switch scheduling {
        case .onDemand, .onDemandPasses:
            pendingRedraw = true
            armDemandFrame()
        case .mainDisplayLink, .reflected, .dedicatedThread, .dedicatedPasses: break
        }
    }

    public func tearDown() {
        windowVisibility = nil
        releaseDrawableLayer()
    }

    public override func layout() {
        super.layout()
        let previousSize = lastSubmittedSize
        updateDrawableSize()
        switch (previousSize, lastSubmittedSize) {
        case let (old, new) where old != new:
            stopMainDisplayLink()
            syncScheduling()
        default: break
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch unsafe window != nil && newWindow !== window {
        case true:
            windowVisibility = nil
            releaseDrawableLayer()
        case false: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowVisibility = unsafe window.map { window in
            NotificationCenter.default.addObserver(of: window, for: NSWindow.DidChangeOcclusionStateMessage.self) { [weak self] _ in self?.syncScheduling() }
        }
        updateDrawableSize()
        syncScheduling()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        stopScheduling()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        updateDrawableSize()
        syncScheduling()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        switch (metalLayer, unsafe window?.backingScaleFactor) {
        case (let layer?, let scale?) where configuration.contentsGravity != nil && layer.contentsScale != scale: releaseDrawableLayer()
        default: updateDrawableSize()
        }
        syncScheduling()
    }

    public nonisolated func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let origin = ObjectIdentifier(link)
        let tick = SurfaceTick(update)
        MainActor.assumeIsolated {
            switch displayLink {
            case let current? where ObjectIdentifier(current) == origin: processDisplayTick(tick)
            default: break
            }
        }
    }

    // --- [RENDERING]

    private var isAttachedToWindow: Bool { !isHiddenOrHasHiddenAncestor && (unsafe window != nil) }

    private var hasVisibleDrawable: Bool { isAttachedToWindow && lastSubmittedSize.width > 0 && lastSubmittedSize.height > 0 && (unsafe window?.occlusionState.contains(.visible) == true) }

    private var canSubmit: Bool { hasVisibleDrawable && !renderActivity.isPaused && budget.permitsShaders }

    private var drawableContext: EffectContext {
        let scale = metalLayer?.contentsScale ?? 1
        return context.withTime(context.time, pixelLength: 1 / scale)
    }

    private var mainCadence: EffectPass.Cadence {
        switch scheduling {
        case .onDemand, .onDemandPasses: .demand
        case .mainDisplayLink, .reflected: budget.isPaused ? .demand : .display
        case .dedicatedThread, .dedicatedPasses: .display
        }
    }

    private func processDisplayTick(_ tick: SurfaceTick) {
        let cadence = mainCadence
        switch frameRing {
        case let ring?
        where canSubmit && recovery == nil && reflectedSubmission == nil && tick.extent == lastSubmittedSize && ring.inFlightCount < configuration.ringDepth.rawValue
            && clock.admits(tick, configuration: configuration) && (cadence == .demand || circuitBreaker.shouldAttemptFrame()):
            switch cadence {
            case .demand:
                displayLink?.isPaused = true
                pendingRedraw = false
            case .display: break
            }
            let (nextClock, context) = clock.advancing(to: tick, context: drawableContext, configuration: configuration, budget: budget)
            do throws(DomainError<MetalPipelineReason>) {
                try tick.validate()
                switch scheduling {
                case .mainDisplayLink(let encoder), .onDemand(let encoder):
                    let ticket = try ring.trySubmit(drawable: { tick.drawable }, presentation: configuration.displayLinkPresentation, label: "Effects.MetalSurface") {
                        graph throws(DomainError<MetalPipelineReason>) in
                        try encoder(&graph, tick.drawable, tick.extent, tick.presentation, context, budget)
                        try tick.validate()
                    }
                    finishSubmission(ticket, clock: nextClock, on: ring, available: tick.gpuTime)
                case .reflected(let bundle, let passes):
                    let renderer = try Renderer.shared(for: ring.device)
                    let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                    submit(try passes(frame), using: renderer, bundle: bundle, tick: tick, on: ring, clock: nextClock)
                case .onDemandPasses(let state, let bundle, let passes):
                    let renderer = try Renderer.shared(for: ring.device)
                    let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                    submit(try passes(frame, state, context, budget), using: renderer, bundle: bundle, tick: tick, on: ring, clock: nextClock, state: state)
                case .dedicatedThread, .dedicatedPasses: break
                }
            } catch { recordSubmissionFailure(error, on: ring) }
        default: break
        }
    }

    private func configureLayer() {
        _ = metalLayer.map { layer in
            layer.device = layer.device ?? MTLCreateSystemDefaultDevice()
            layer.pixelFormat = configuration.pixels.drawablePixelFormat
            layer.colorspace = configuration.pixels.drawableColorSpace.cgColorSpace
            layer.wantsExtendedDynamicRangeContent = configuration.pixels.dynamicRange.isExtended
            layer.presentsWithTransaction =
                switch scheduling {
                case .dedicatedThread, .dedicatedPasses: false
                case .mainDisplayLink, .onDemand, .reflected, .onDemandPasses: configuration.presentsWithTransaction
                }
            layer.framebufferOnly = configuration.drawableAccess == .renderAttachment
            layer.maximumDrawableCount = configuration.ringDepth.rawValue
            updateDrawableSize()
        }
    }

    private func mountDrawableLayer() {
        let drawableLayer = CAMetalLayer()
        _ = configuration.contentsGravity.map { drawableLayer.contentsGravity = $0 }
        metalLayer = drawableLayer
        configureLayer()
        switch drawableLayer.device {
        case let device?:
            do throws(DomainError<MetalPipelineReason>) {
                let ring = try FrameRing(device: device, depth: configuration.ringDepth, label: "Effects.MetalSurface")
                try ring.residency.attachLayer(drawableLayer, to: ring.commandQueue, owner: self, evictable: false)
                layer?.addSublayer(drawableLayer)
                frameRing = ring
                pipelineError = nil
            } catch { pipelineError = error }
        case nil: pipelineError = .init(subject: "Effects.MetalSurface", reason: .metal4Unsupported)
        }
    }

    private func releaseDrawableLayer() {
        stopScheduling()
        metalLayer?.removeFromSuperlayer()
        metalLayer = nil
        frameRing = nil
        lastSubmittedSize = .zero
        presentationGeneration &+= 1
        switch (lastPresentation.take(), onPresentation) {
        case (.some, let notify?):
            Task { @MainActor [self] in
                switch lastPresentation {
                case nil: notify(nil)
                case .some: break
                }
            }
        case (nil, _), (_, nil): break
        }
    }

    private func updateDrawableSize() {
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
        default: break
        }
    }

    private func syncScheduling() {
        switch (metalLayer, budget.permitsShaders) {
        case (nil, true) where isAttachedToWindow: mountDrawableLayer()
        case (.some, false): releaseDrawableLayer()
        default: break
        }
        let range = configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        switch scheduling {
        case .mainDisplayLink, .reflected, .onDemand, .onDemandPasses:
            stopDedicatedRunner()
            switch (canSubmit, mainCadence) {
            case (false, _): stopMainDisplayLink()
            case (true, .demand):
                pendingRedraw = true
                armDemandFrame()
            case (true, .display):
                pendingRedraw = false
                armDisplayLink(range: range)
            }
        case .dedicatedThread(let stackSize, let state, let encoder):
            stopMainDisplayLink()
            syncDedicatedRunner(stackSize: stackSize, state: state, program: .direct(encoder), frameRateRange: range)
        case .dedicatedPasses(let stackSize, let state, let bundle, let passes):
            stopMainDisplayLink()
            syncDedicatedRunner(stackSize: stackSize, state: state, program: .passes(bundle, passes), frameRateRange: range)
        }
    }

    private func armDemandFrame() {
        switch (mainCadence, frameRing) {
        case (.demand, let ring?) where pendingRedraw && canSubmit && ring.inFlightCount < configuration.ringDepth.rawValue && reflectedSubmission == nil && recovery == nil:
            armDisplayLink(range: configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget))
        default: break
        }
    }

    private func armDisplayLink(range: CAFrameRateRange) {
        switch (displayLink, metalLayer) {
        case (let link?, _):
            link.preferredFrameRateRange = range
            link.isPaused = false
        case (nil, let layer?):
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            link.preferredFrameRateRange = range
            link.add(to: .main, forMode: .common)
            displayLink = link
        case (nil, nil): break
        }
    }

    private func syncDedicatedRunner(stackSize: Int, state: State, program: BackgroundRenderSnapshot<State>.Program, frameRateRange: CAFrameRateRange) {
        let stackSize = max(MetalSurfaceRenderThread.minimumStackSize, stackSize)
        switch dedicated {
        case let active? where active.stackSize != stackSize: stopDedicatedRunner()
        default: break
        }
        let snapshot = BackgroundRenderSnapshot(
            state: state, context: drawableContext, budget: budget, renderActivity: renderActivity, configuration: configuration, visibleExtent: hasVisibleDrawable ? lastSubmittedSize : nil,
            program: program, observePresentation: presentationObserver())
        let playback: DedicatedDisplayLinkRunner.Playback = snapshot.isActive ? .playing(frameRateRange) : .paused
        switch (dedicated, metalLayer, frameRing, playback) {
        case (let active?, _, _, _):
            active.delegate.update(snapshot)
            active.runner.update(playback)
        case (nil, let layer?, let ring?, .playing):
            let handler = BackgroundRenderDelegate(snapshot: snapshot, frameRing: ring)
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = handler
            let runner = DedicatedDisplayLinkRunner(stackSize: stackSize, displayLink: link)
            dedicated = (handler, runner, stackSize)
            runner.update(playback)
        default: break
        }
    }

    private func stopScheduling() {
        stopMainDisplayLink()
        stopDedicatedRunner()
    }

    private func stopMainDisplayLink() {
        generation &+= 1
        clock.pause()
        reflectedSubmission?.cancel()
        reflectedSubmission = nil
        recovery?.cancel()
        recovery = nil
        pendingRedraw = false
        switch displayLink.take() {
        case let link?:
            presentationGeneration &+= 1
            link.invalidate()
        case nil: break
        }
    }

    private func stopDedicatedRunner() {
        switch dedicated.take() {
        case let active?:
            presentationGeneration &+= 1
            active.delegate.stop()
            active.runner.update(.stopped)
        case nil: break
        }
    }

    // --- [PRESENTATION]

    private func presentationObserver() -> (@Sendable (State, any CAMetalDrawable) -> Void)? {
        let origin = presentationGeneration
        return onPresentation.map { _ in
            { @Sendable [weak self] state, drawable in
                drawable.addPresentedHandler { [weak self] presented in
                    let timestamp = presented.presentedTime
                    let order = (timestamp, presented.drawableID)
                    Task { @MainActor [weak self] in
                        switch (self, timestamp) {
                        case (let surface?, 0) where surface.presentationGeneration == origin && surface.lastPresentation.map({ $0.order.1 < order.1 }) != false:
                            switch surface.configuration.presentation {
                            case .immediate, .afterMinimumDuration: surface.requestRedraw()
                            case .manual: break
                            }
                        case (let surface?, let time) where time > 0 && time.isFinite && surface.presentationGeneration == origin && surface.lastPresentation.map({ $0.order < order }) != false:
                            let previous = surface.lastPresentation?.state
                            surface.lastPresentation = (order, state)
                            switch previous {
                            case let previous? where previous == state: break
                            default: surface.onPresentation?(state)
                            }
                        default: break
                        }
                    }
                }
            }
        }
    }

    // --- [SUBMISSION]
    private func submit(_ passes: [Pass], using renderer: Renderer, bundle: Bundle?, tick: SurfaceTick, on ring: FrameRing, clock: SurfaceRenderClock, state: State? = nil) {
        switch passes.first {
        case nil: break
        case .some:
            let presentation = configuration.displayLinkPresentation
            let generation = generation
            switch state {
            case let state?: presentationObserver()?(state, tick.drawable)
            case nil: break
            }
            reflectedSubmission = Task { @MainActor [weak self] in
                let result = await Result { () async throws(DomainError<MetalPipelineReason>) in
                    try await renderer.submit(passes, on: ring, bundle: bundle, drawable: tick.drawable, presentation: presentation, label: "Effects.MetalSurface", validate: tick.validate)
                }
                switch self {
                case let surface? where surface.generation == generation:
                    surface.reflectedSubmission = nil
                    switch result {
                    case .success(let ticket): surface.finishSubmission(ticket, clock: clock, on: ring, available: tick.gpuTime)
                    case .failure(let error): surface.recordSubmissionFailure(error, on: ring)
                    }
                    surface.armDemandFrame()
                default: break
                }
            }
        }
    }

    private func finishSubmission(_ ticket: GPUSubmission?, clock: SurfaceRenderClock, on ring: FrameRing, available: TimeInterval) {
        switch ticket {
        case let ticket?:
            self.clock = clock
            let generation = generation
            Task { @MainActor [weak self] in
                let result = await Result { () async throws(DomainError<MetalPipelineReason>) in try await ticket.completion() }
                switch self {
                case let surface? where surface.generation == generation:
                    surface.recordResult(result, on: ring, available: available)
                    surface.armDemandFrame()
                default: break
                }
            }
        case nil: pendingRedraw = mainCadence == .demand
        }
    }

    private func recordSubmissionFailure(_ error: DomainError<MetalPipelineReason>, on ring: FrameRing) {
        switch error.reason {
        case .cancelled:
            pendingRedraw = mainCadence == .demand
            armDemandFrame()
        default: recordResult(.failure(error), on: ring)
        }
    }

    private func recordResult(_ result: Result<GPUCommitMetrics, DomainError<MetalPipelineReason>>, on ring: FrameRing, available: TimeInterval? = nil) {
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
                    let result = await Result { () async throws(DomainError<MetalPipelineReason>) in try await ring.recoverFromFault() }
                    switch self {
                    case let surface? where surface.generation == generation:
                        surface.recovery = nil
                        switch result {
                        case .success:
                            surface.circuitBreaker.reset()
                            surface.syncScheduling()
                        case .failure(let error): surface.pipelineError = error
                        }
                    default: break
                    }
                }
            default: break
            }
        case .failure: break
        }
    }
}

extension MetalSurfaceView where State == EmptySurfaceState {
    public convenience init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), context: EffectContext = .idle, budget: EffectBudget = .full, renderActivity: RenderActivity = .active,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void
    ) { self.init(scheduling: .mainDisplayLink(encoder: encoder), configuration: configuration, context: context, budget: budget, renderActivity: renderActivity) }

    public func update(
        configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void
    ) { update(configuration: configuration, context: context, budget: budget, renderActivity: renderActivity, scheduling: .mainDisplayLink(encoder: encoder)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalSurface<State: Equatable & Sendable>: NSViewRepresentable {
    private let configuration: MetalSurfaceConfiguration
    private let scheduling: MetalSurfaceScheduling<State>
    private let authoredColors: Set<Color>
    private let onPresentation: (@MainActor @Sendable (State?) -> Void)?

    public init(
        scheduling: MetalSurfaceScheduling<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), authoredColors: Set<Color> = [],
        onPresentation: (@MainActor @Sendable (State?) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.scheduling = scheduling
        self.authoredColors = authoredColors
        self.onPresentation = onPresentation
    }

    public func makeNSView(context: Context) -> MetalSurfaceView<State> {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, authoredColors: authoredColors)
        let budget = EffectPowerState.shared.budget(for: environment.renderActivity, motion: environment.motionPolicy)
        let surface = MetalSurfaceView(scheduling: scheduling, configuration: configuration, context: effectContext, budget: budget, renderActivity: environment.renderActivity)
        surface.onPresentation = onPresentation
        return surface
    }

    public func updateNSView(_ nsView: MetalSurfaceView<State>, context: Context) {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, authoredColors: authoredColors)
        let budget = EffectPowerState.shared.budget(for: environment.renderActivity, motion: environment.motionPolicy)
        nsView.onPresentation = onPresentation
        nsView.update(configuration: configuration, context: effectContext, budget: budget, renderActivity: environment.renderActivity, scheduling: scheduling)
    }

    public static func dismantleNSView(_ nsView: MetalSurfaceView<State>, coordinator _: ()) { nsView.tearDown() }
}

extension MetalSurface where State == EmptySurfaceState {
    public init(
        bundle: Bundle? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        @PassBuilder passes: @escaping @MainActor @Sendable (Frame) throws(DomainError<MetalPipelineReason>) -> [Pass]
    ) { self.init(scheduling: .reflected(bundle: bundle, passes: passes), configuration: configuration) }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> Void
    ) { self.init(scheduling: .mainDisplayLink(encoder: encoder), configuration: configuration) }
}
