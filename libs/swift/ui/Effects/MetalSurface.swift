public import AppKit
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import Foundation
public import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering
public import SwiftUI
internal import Synchronization
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalSurfaceRenderThread: Sendable {
    public static let defaultStackSize = 8 * 1024 * 1024
    public static let minimumStackSize = 512 * 1024
}

public enum MetalSurfaceExecutionPolicy: Equatable, Hashable, Sendable {
    case sharedRunLoop(maxTicksPerTurn: Int = 4)
    case dedicatedThread(stackSize: Int = MetalSurfaceRenderThread.defaultStackSize)

    internal var maxTicksPerTurn: Int {
        switch self {
        case .sharedRunLoop(let limit): max(1, limit)
        case .dedicatedThread: Int.max
        }
    }
}

public struct EmptySurfaceState: Equatable, Hashable, Sendable { public init() {} }

public enum MetalSurfaceScheduling<State: Equatable & Sendable>: Sendable {
    case mainDisplayLink(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case onDemand(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case session(
        cadence: EffectPass.Cadence = .display,
        encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
    case statefulSession(
        state: State, cadence: EffectPass.Cadence = .display,
        encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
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

    fileprivate var requestedCadence: EffectPass.Cadence {
        switch self {
        case .onDemand, .onDemandPasses: .demand
        case .session(let cadence, _), .statefulSession(_, let cadence, _), .dedicatedSession(_, _, let cadence, _), .dedicatedPasses(_, _, _, let cadence, _, _): cadence
        case .mainDisplayLink, .reflected, .dedicatedThread: .display
        }
    }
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
    public enum DrawableAccess: Equatable, Hashable, Sendable {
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

    package enum EmptyFrame: Equatable, Sendable {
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
    public var executionPolicy: MetalSurfaceExecutionPolicy
    public var contentRevision: UInt64?
    package var contentsGravity: CALayerContentsGravity?
    package var emptyFrame: EmptyFrame = .skip

    public init(
        pixels: PixelContract = .edr, preferredMinimumFrameRate: Float = 0, preferredMaximumFrameRate: Float = 0, preferredFrameRate: Float = 0, presentsWithTransaction: Bool = false,
        ringDepth: RingDepth = .triple, presentation: Presentation = .immediate, frameBudgetSeconds: TimeInterval = 1.0 / 60.0, drawableAccess: DrawableAccess = .shaderReadWrite,
        preferredFrameLatency: Float? = nil, maximumFrameDelta: TimeInterval? = 0.1, dynamicRangePreference: SurfaceDynamicRange? = nil,
        executionPolicy: MetalSurfaceExecutionPolicy = .sharedRunLoop(), contentRevision: UInt64? = nil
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
        self.executionPolicy = executionPolicy
        self.contentRevision = contentRevision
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

private struct SurfaceDisplaySignature: Equatable, Sendable {
    let deviceID: UInt64
    let pixelFormat: MTLPixelFormat
    let colorSpace: PixelColorSpace
    let dynamicRange: SurfaceDynamicRange
    let headroom: CGFloat
    let drawableAccess: MetalSurfaceConfiguration.DrawableAccess
    let presentsWithTransaction: Bool
    let ringDepth: RingDepth
    let contentsGravity: CALayerContentsGravity?
}

private struct PreparationKey: Equatable, Sendable {
    let deviceID: UInt64
    let pixelFormat: MTLPixelFormat
    let pipelines: Set<EffectLibrary.Pipeline>
}

private struct SurfaceHostState: Equatable, Sendable {
    enum CompletionState: Equatable, Sendable {
        case idle
        case pending(revision: UInt64)
        case completed(revision: UInt64)
        case failed(revision: UInt64)
    }

    var generation: UInt64 = 0
    var drawableSize: CGSize = .zero
    var displaySignature: SurfaceDisplaySignature?
    var demandRevision: UInt64 = 0
    var submittedRevision: UInt64?
    var completion: CompletionState = .idle
    var pendingAttempt = false
    var waitingForCapacity = false
    var recoveredGeneration: UInt64?

    var needsDemandSubmission: Bool {
        switch completion {
        case .completed(let done) where done == demandRevision && !pendingAttempt: false
        case .pending(let active) where active == demandRevision && !pendingAttempt: false
        default: pendingAttempt || submittedRevision != demandRevision
        }
    }

    var canAttemptRecovery: Bool { recoveredGeneration != generation }

    mutating func invalidateDemand() {
        demandRevision &+= 1
        pendingAttempt = true
        waitingForCapacity = false
    }

    mutating func advanceGeneration() {
        generation &+= 1
        pendingAttempt = false
        waitingForCapacity = false
        submittedRevision = nil
        completion = .idle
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
    var isStale: Bool { deadline - CACurrentMediaTime() <= 0 }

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

private enum DisplayLinkPlayback: Equatable, Sendable {
    case playing(range: CAFrameRateRange, latency: Float)
    case paused
    case stopped
}

private enum BackgroundExecutionMode: Equatable, Sendable {
    case sharedRunLoop(maxTicksPerTurn: Int)
    case dedicatedThread(stackSize: Int)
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

private final class SharedTickScheduler: Sendable {
    private struct TurnState: Sendable {
        var turnTimestamp: CFTimeInterval = 0
        var ticksInTurn = 0
        var priority: Set<UUID> = []
        var nextDeferred: Set<UUID> = []
    }

    private let state = Mutex(TurnState())

    func admit(id: UUID, targetTimestamp: CFTimeInterval, maxTicksPerTurn: Int) -> Bool {
        let limit = max(1, maxTicksPerTurn)
        return state.withLock { current in
            switch abs(targetTimestamp - current.turnTimestamp) > 0.001 {
            case true:
                current.turnTimestamp = targetTimestamp
                current.ticksInTurn = 0
                current.priority = current.nextDeferred
                current.nextDeferred.removeAll(keepingCapacity: true)
            case false: ()
            }
            switch (current.priority.remove(id) != nil, current.ticksInTurn < limit) {
            case (true, _), (false, true):
                current.ticksInTurn += 1
                return true
            case (false, false):
                current.nextDeferred.insert(id)
                return false
            }
        }
    }

    func unregister(id: UUID) {
        state.withLock { current in
            current.priority.remove(id)
            current.nextDeferred.remove(id)
        }
    }
}

private struct DisplayLinkFactory: @unchecked Sendable {
    // QuartzCore binds the drawable source during construction. The run-loop thread then owns the link.
    private let layer: CAMetalLayer
    private let delegate: any CAMetalDisplayLinkDelegate & Sendable

    init(layer: CAMetalLayer, delegate: any CAMetalDisplayLinkDelegate & Sendable) {
        self.layer = layer
        self.delegate = delegate
    }

    func make() -> CAMetalDisplayLink {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = delegate
        return link
    }
}

private final class SharedLoopMailbox: Sendable {
    enum Command: Sendable {
        case register(id: UUID, factory: DisplayLinkFactory, playback: DisplayLinkPlayback)
        case update(id: UUID, playback: DisplayLinkPlayback)
        case wake(id: UUID)
        case unregister(id: UUID)
    }

    private struct LoopState: Sendable {
        var commands: [Command] = []
        var wakeup: (CFRunLoop, CFRunLoopSource)?
    }

    private let state = Mutex(LoopState())

    func setWakeup(_ wakeup: (CFRunLoop, CFRunLoopSource)?) { state.withLock { $0.wakeup = wakeup } }

    func enqueue(_ command: Command) {
        state.withLock { current in
            current.commands.append(command)
            switch current.wakeup {
            case (let loop, let source)?:
                CFRunLoopSourceSignal(source)
                CFRunLoopWakeUp(loop)
            case nil: ()
            }
        }
    }

    func drain() -> [Command] {
        state.withLock { current in
            let drained = current.commands
            current.commands = []
            return drained
        }
    }
}

private final class SharedDisplayLinkRunLoop: Thread {
    @MainActor static let shared = SharedDisplayLinkRunLoop()

    let scheduler = SharedTickScheduler()
    let mailbox = SharedLoopMailbox()
    private var links: [UUID: (link: CAMetalDisplayLink, playback: DisplayLinkPlayback)] = [:]

    private override init() {
        super.init()
        name = "Effects.MetalSurface.SharedRenderLoop"
        qualityOfService = .userInteractive
        stackSize = MetalSurfaceRenderThread.defaultStackSize
        start()
    }

    func register(id: UUID, factory: DisplayLinkFactory, playback: DisplayLinkPlayback) { mailbox.enqueue(.register(id: id, factory: factory, playback: playback)) }

    func update(id: UUID, playback: DisplayLinkPlayback) { mailbox.enqueue(.update(id: id, playback: playback)) }

    func unregister(id: UUID) {
        scheduler.unregister(id: id)
        mailbox.enqueue(.unregister(id: id))
    }

    override func main() {
        var sourceContext = unsafe CFRunLoopSourceContext()
        unsafe sourceContext.info = Unmanaged.passUnretained(self).toOpaque()
        unsafe sourceContext.perform = { info in
            switch unsafe info {
            case let pointer?:
                let loop = unsafe Unmanaged<SharedDisplayLinkRunLoop>.fromOpaque(pointer).takeUnretainedValue()
                loop.drainCommands()
            case nil: ()
            }
        }
        switch (CFRunLoopGetCurrent(), unsafe CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext)) {
        case (let loop?, let source?):
            CFRunLoopAddSource(loop, source, CFRunLoopMode.commonModes)
            mailbox.setWakeup((loop, source))
            CFRunLoopSourceSignal(source)
            CFRunLoopRun()
            mailbox.setWakeup(nil)
            links.values.forEach { entry in entry.link.invalidate() }
            links.removeAll()
            CFRunLoopSourceInvalidate(source)
        default: ()
        }
    }

    private func drainCommands() {
        mailbox.drain().forEach { command in
            switch command {
            case .register(let id, let factory, let playback):
                let link = factory.make()
                link.add(to: .current, forMode: .common)
                apply(playback, to: link)
                links[id] = (link, playback)
            case .update(let id, let playback):
                switch links[id] {
                case let existing?:
                    apply(playback, to: existing.link)
                    links[id] = (existing.link, playback)
                case nil: ()
                }
            case .wake(let id):
                switch links[id] {
                case (let link, .playing(let range, let latency))?:
                    link.preferredFrameRateRange = range
                    link.preferredFrameLatency = latency
                    link.isPaused = false
                default: ()
                }
            case .unregister(let id):
                switch links.removeValue(forKey: id) {
                case let existing?:
                    existing.link.isPaused = true
                    existing.link.invalidate()
                case nil: ()
                }
            }
        }
    }

    private func apply(_ playback: DisplayLinkPlayback, to link: CAMetalDisplayLink) {
        switch playback {
        case .playing(let range, let latency):
            link.preferredFrameRateRange = range
            link.preferredFrameLatency = latency
            link.isPaused = false
        case .paused, .stopped: link.isPaused = true
        }
    }
}

private final class DedicatedLoopMailbox: Sendable {
    private let state = Mutex<(playback: DisplayLinkPlayback, wakeup: (CFRunLoop, CFRunLoopSource)?)>((.paused, nil))

    func setWakeup(_ wakeup: (CFRunLoop, CFRunLoopSource)?) -> DisplayLinkPlayback {
        state.withLock { current in
            current.wakeup = wakeup
            return current.playback
        }
    }

    func currentPlayback() -> DisplayLinkPlayback { state.withLock(\.playback) }

    func update(_ playback: DisplayLinkPlayback) {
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

    func wake() {
        state.withLock { current in
            switch (current.playback, current.wakeup) {
            case (.playing, (let loop, let source)?):
                CFRunLoopSourceSignal(source)
                CFRunLoopWakeUp(loop)
            default: ()
            }
        }
    }
}

private final class DedicatedDisplayLinkRunner: Thread {
    let mailbox = DedicatedLoopMailbox()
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

    func update(_ playback: DisplayLinkPlayback) {
        switch playback {
        case .stopped: cancel()
        case .playing, .paused: ()
        }
        mailbox.update(playback)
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
            let initial = mailbox.setWakeup((loop, source))
            displayLink.isPaused = true
            switch initial {
            case .stopped: ()
            case .paused, .playing:
                CFRunLoopSourceSignal(source)
                CFRunLoopRun()
            }
            _ = mailbox.setWakeup(nil)
            displayLink.invalidate()
            CFRunLoopSourceInvalidate(source)
        default: displayLink.invalidate()
        }
    }

    private func applyPlayback(in loop: CFRunLoop) {
        switch mailbox.currentPlayback() {
        case .playing(let range, let latency):
            displayLink.preferredFrameRateRange = range
            displayLink.preferredFrameLatency = latency
            displayLink.isPaused = false
        case .paused: displayLink.isPaused = true
        case .stopped: CFRunLoopStop(loop)
        }
    }
}

private enum BackgroundRunnerHandle {
    case shared(id: UUID, loop: SharedDisplayLinkRunLoop)
    case dedicated(DedicatedDisplayLinkRunner)

    func update(_ playback: DisplayLinkPlayback) {
        switch self {
        case .shared(let id, let loop): loop.update(id: id, playback: playback)
        case .dedicated(let runner): runner.update(playback)
        }
    }

    func stop() {
        switch self {
        case .shared(let id, let loop): loop.unregister(id: id)
        case .dedicated(let runner): runner.update(.stopped)
        }
    }

    var wakeAction: @Sendable () -> Void {
        switch self {
        case .shared(let id, let loop):
            let mailbox = loop.mailbox
            return { [weak mailbox] in mailbox?.enqueue(.wake(id: id)) }
        case .dedicated(let runner):
            let mailbox = runner.mailbox
            return { [weak mailbox] in mailbox?.wake() }
        }
    }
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
    private struct CompletionJob: Sendable {
        let ticket: GPUSubmission
        let ring: FrameRing
        let session: ComputeEffectSession
        let generation: UInt64
        let revision: UInt64
        let available: TimeInterval
        let presentation: MetalSurfaceConfiguration.Presentation
        let drawableID: Int
    }

    private struct PassJob: Sendable {
        let passes: [Pass]
        let renderer: Renderer
        let bundle: Bundle?
        let tick: SurfaceTick
        let active: BackgroundRenderSnapshot<State>
        let clock: SurfaceRenderClock
        let generation: UInt64
        let revision: UInt64
    }

    private struct Lifecycle: Sendable {
        enum Completion: Equatable, Sendable {
            case pending
            case finished
        }

        var snapshot: BackgroundRenderSnapshot<State>
        var clock = SurfaceRenderClock()
        var generation: UInt64 = 0
        var demandRevision: UInt64 = 0
        var staticFrame: (revision: UInt64, completion: Completion)?
        var pendingAttempt = false
        var waitingForCapacity = false
        var isPreparing = false
        var recoveredGeneration: UInt64?
        var recovery: Task<Void, Never>?
        var wakeLink: (@Sendable () -> Void)?
        var isStopped = false

        var needsDemandFrame: Bool {
            switch (snapshot.isDemandDriven, staticFrame) {
            case (false, _): true
            case (true, (let done, .finished)?) where done == demandRevision && !pendingAttempt: false
            case (true, (let active, .pending)?) where active == demandRevision && !pendingAttempt: false
            case (true, _): true
            }
        }

        mutating func invalidate(pausingClock: Bool = true, cancelRecovery: Bool = false) -> Task<Void, Never>? {
            clock = pausingClock ? clock.paused : clock
            generation &+= 1
            isPreparing = false
            waitingForCapacity = false
            return cancelRecovery ? recovery.take() : nil
        }
    }

    let frameRing: FrameRing
    let session: ComputeEffectSession
    private let surfaceID: UUID
    private let scheduler: SharedTickScheduler?
    private let requests: SurfacePresentationRequests
    private let circuitBreaker: Mutex<GPUCircuitBreaker>
    private let lifecycle: Mutex<Lifecycle>
    private let failures = Mutex<(error: RenderingError?, recovering: Bool)>((nil, false))
    private let completionContinuation: AsyncStream<CompletionJob>.Continuation
    private let passContinuation: AsyncStream<PassJob>.Continuation
    private let workers: Mutex<[Task<Void, Never>]>

    init(id: UUID, snapshot: BackgroundRenderSnapshot<State>, frameRing: FrameRing, session: ComputeEffectSession, requests: SurfacePresentationRequests, scheduler: SharedTickScheduler?) {
        self.surfaceID = id
        self.frameRing = frameRing
        self.session = session
        self.requests = requests
        self.scheduler = scheduler
        self.lifecycle = Mutex(Lifecycle(snapshot: snapshot))
        self.circuitBreaker = Mutex(GPUCircuitBreaker(frameBudgetSeconds: snapshot.configuration.frameBudgetSeconds))
        let (completionStream, completionContinuation) = AsyncStream.makeStream(of: CompletionJob.self)
        let (passStream, passContinuation) = AsyncStream.makeStream(of: PassJob.self, bufferingPolicy: .bufferingNewest(1))
        self.completionContinuation = completionContinuation
        self.passContinuation = passContinuation
        self.workers = Mutex([])
        super.init()
        let completionWorker = Task<Void, Never> { [weak self] in
            await completionStream.forEach { job in
                let result = await Result { () async throws(RenderingError) in try await job.ticket.completion() }
                self?.finish(result, job: job)
            }
        }
        let passWorker = Task<Void, Never> { [weak self] in await passStream.forEach { job in await self?.executePassJob(job) } }
        workers.withLock { $0 = [completionWorker, passWorker] }
    }

    deinit {
        passContinuation.finish()
        completionContinuation.finish()
    }

    func setWakeAction(_ wake: @escaping @Sendable () -> Void) { lifecycle.withLock { $0.wakeLink = wake } }

    func updateBudget(_ seconds: TimeInterval) { circuitBreaker.withLock { $0 = GPUCircuitBreaker(frameBudgetSeconds: seconds) } }

    var currentCircuitBreaker: GPUCircuitBreaker { circuitBreaker.withLock { $0 } }
    var lastError: RenderingError? { failures.withLock { $0.error } }

    func update(_ snapshot: BackgroundRenderSnapshot<State>, invalidatingFrame: Bool) -> Bool {
        let needsFrame = lifecycle.withLock { current -> Bool in
            let previous = current.snapshot
            current.snapshot = snapshot
            let requestChanged = previous.configuration.presentation != snapshot.configuration.presentation && snapshot.configuration.presentation.isOnRequest
            let pausesClock = previous.visibleExtent != snapshot.visibleExtent || (snapshot.budget.isPaused && !previous.budget.isPaused) || !snapshot.isActive
            let redraw = invalidatingFrame || pausesClock || requestChanged
            current.demandRevision &+= redraw ? 1 : 0
            current.pendingAttempt = current.pendingAttempt || redraw
            switch pausesClock || requestChanged {
            case true: _ = current.invalidate(pausingClock: pausesClock)
            case false: ()
            }
            return snapshot.isActive && current.needsDemandFrame && requests.needsFrame(for: snapshot.configuration.presentation)
        }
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
        let recoveryTask = lifecycle.withLock { current -> Task<Void, Never>? in
            current.isStopped = true
            current.wakeLink = nil
            current.snapshot.visibleExtent = nil
            return current.invalidate(pausingClock: true, cancelRecovery: true)
        }
        failures.withLock { state in state.recovering = false }
        recoveryTask?.cancel()
        passContinuation.finish()
        completionContinuation.finish()
        let activeWorkers = workers.withLock { list -> [Task<Void, Never>] in
            let current = list
            list.removeAll()
            return current
        }
        activeWorkers.forEach { $0.cancel() }
        session.endResidency()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let tick = SurfaceTick(update)
        switch tick.isStale {
        case true: return
        case false: ()
        }
        let (active, generation, revision, clock, staticFrame, isStopped) = lifecycle.withLock { current in
            let completion = current.snapshot.isDemandDriven && current.staticFrame?.revision == current.demandRevision ? current.staticFrame?.completion : nil
            return (current.snapshot, current.generation, current.demandRevision, current.clock, completion, current.isStopped)
        }
        switch isStopped {
        case true:
            link.isPaused = true
            return
        case false: ()
        }
        let admittedByFairness = scheduler?.admit(id: surfaceID, targetTimestamp: tick.deadline, maxTicksPerTurn: active.configuration.executionPolicy.maxTicksPerTurn) ?? true
        switch admittedByFairness {
        case false: return
        case true: ()
        }
        let room = frameRing.inFlightCount < active.configuration.ringDepth.rawValue
        switch (active.visibleExtent, staticFrame, room) {
        case (_, .pending, _): ()
        case (_, _, _) where !requests.needsFrame(for: active.configuration.presentation): link.isPaused = true
        case (_, .finished, _): link.isPaused = true
        case (let size?, nil, false) where active.isActive && size == tick.extent:
            lifecycle.withLock { current in
                current.waitingForCapacity = true
                current.pendingAttempt = true
            }
        case (let size?, nil, true)
        where active.isActive && size == tick.extent && clock.admits(tick, configuration: active.configuration) && !failures.withLock(\.recovering)
            && reservePreparation(generation, onDemand: active.isDemandDriven):
            let (nextClock, context) = clock.advancing(to: tick, context: active.context, configuration: active.configuration, budget: active.budget, nominalInterval: active.nominalInterval)
            do throws(RenderingError) {
                try tick.validate()
                switch active.program {
                case .direct(let encode):
                    defer { finishPreparation(generation) }
                    let nextDrawable = { tick.drawable }
                    let gate = PresentationGate()
                    let ticket = try frameRing.trySubmit(drawable: nextDrawable, presentation: active.configuration.drawablePresentation, label: "Effects.MetalSurface.Background") {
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
                    let ticket = try frameRing.trySubmit(drawable: nextDrawable, presentation: active.configuration.drawablePresentation, label: "Effects.MetalSurface.Background") {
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
                recordFailure(error, generation: generation, budget: active.configuration.frameBudgetSeconds)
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
                current.pendingAttempt = attempt ? false : current.pendingAttempt
                current.waitingForCapacity = false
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
            let job = PassJob(passes: passes, renderer: renderer, bundle: bundle, tick: tick, active: active, clock: clock, generation: generation, revision: revision)
            passContinuation.yield(job)
        }
    }

    private func executePassJob(_ job: PassJob) async {
        defer { finishPreparation(job.generation) }
        do throws(RenderingError) {
            try validate(job.tick, generation: job.generation)
            let gate = PresentationGate()
            job.active.observePresentation?(job.active.state, job.tick.drawable, gate)
            let ticket = try await job.renderer.submit(
                job.passes, on: frameRing, bundle: job.bundle, drawable: job.tick.drawable, presentation: job.active.configuration.drawablePresentation, label: "Effects.MetalSurface.Background",
                validate: { [weak self] () throws(RenderingError) in
                    switch self {
                    case let owner?: try owner.validate(job.tick, generation: job.generation)
                    case nil: throw .init(.cancelled)
                    }
                })
            let transactional = job.active.configuration.presentsWithTransaction
            let scheduled = !transactional || !Task.isCancelled
            gate.setCommitted(scheduled)
            job.tick.present(ticket, transactionally: transactional && scheduled)
            commit(ticket, clock: job.clock, generation: job.generation, revision: job.revision, tick: job.tick, scheduled: scheduled)
        } catch { recordFailure(error, generation: job.generation, budget: job.active.configuration.frameBudgetSeconds) }
    }

    private func validate(_ tick: SurfaceTick, generation: UInt64) throws(RenderingError) {
        let validTick: SurfaceTick? = lifecycle.withLock { current in
            !current.isStopped && current.generation == generation && requests.needsFrame(for: current.snapshot.configuration.presentation) ? tick : nil
        }
        switch validTick {
        case let tick?: try tick.validate()
        case nil: throw .init(.cancelled)
        }
    }

    private func finishPreparation(_ generation: UInt64) {
        let wake = lifecycle.withLock { current -> (@Sendable () -> Void)? in
            switch current.generation {
            case generation:
                current.isPreparing = false
                return current.pendingAttempt && current.snapshot.isActive ? current.wakeLink : nil
            default: return nil
            }
        }
        wake?()
    }

    private func commit(_ ticket: GPUSubmission?, clock: SurfaceRenderClock, generation: UInt64, revision: UInt64, tick: SurfaceTick, scheduled: Bool = true) {
        let available = tick.gpuTime
        switch ticket {
        case let ticket?:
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
            let job = CompletionJob(
                ticket: ticket, ring: frameRing, session: session, generation: generation, revision: revision, available: available, presentation: presentation ?? .immediate, drawableID: drawableID)
            completionContinuation.yield(job)
        case nil:
            lifecycle.withLock { current in
                switch current.generation {
                case generation:
                    current.waitingForCapacity = true
                    current.pendingAttempt = true
                default: ()
                }
            }
        }
    }

    private func finish(_ result: Result<GPUCommitMetrics, RenderingError>, job: CompletionJob) {
        let (activeGeneration, wake) = lifecycle.withLock { current -> (UInt64, (@Sendable () -> Void)?) in
            switch (current.generation, current.staticFrame?.revision, result) {
            case (job.generation, .some(job.revision), .success): current.staticFrame = (job.revision, .finished)
            case (job.generation, .some(job.revision), .failure):
                current.staticFrame = nil
                requests.record(false, drawableID: job.drawableID, for: job.presentation)
            default: ()
            }
            let shouldWake =
                !current.isStopped && current.snapshot.isActive && (current.waitingForCapacity || current.pendingAttempt || current.needsDemandFrame)
                && job.ring.inFlightCount < current.snapshot.configuration.ringDepth.rawValue
            current.waitingForCapacity = false
            return (current.generation, shouldWake ? current.wakeLink : nil)
        }
        switch (activeGeneration, result) {
        case (job.generation, .success(let metrics)):
            failures.withLock { $0.error = nil }
            circuitBreaker.withLock { $0.recordCommitDuration(max(0, metrics.gpuEndTime - metrics.gpuStartTime), available: job.available) }
        case (_, .failure(let error)): recordFailure(error, generation: job.generation, budget: currentCircuitBreaker.frameBudgetSeconds)
        case (_, .success): ()
        }
        wake?()
    }

    private func recordFailure(_ error: RenderingError, generation: UInt64, budget: TimeInterval) {
        switch error.reason {
        case .cancelled:
            let wake = lifecycle.withLock { current -> (@Sendable () -> Void)? in
                switch current.generation == generation && current.snapshot.isDemandDriven && current.snapshot.isActive {
                case true:
                    current.pendingAttempt = true
                    return current.wakeLink
                case false: return nil
                }
            }
            wake?()
        default:
            circuitBreaker.withLock { breaker in breaker.recordCommitDuration(budget + 1) }
            let canRecover = lifecycle.withLock { current -> Bool in
                switch current.generation == generation && current.recoveredGeneration != generation && !current.isStopped {
                case true:
                    current.recoveredGeneration = generation
                    return true
                case false: return false
                }
            }
            let recoveryRing: FrameRing? = failures.withLock { state in
                state.error = error
                switch (canRecover, state.recovering, frameRing.faultedSubmissionID) {
                case (true, false, .some):
                    state.recovering = true
                    return frameRing
                default: return nil
                }
            }
            switch recoveryRing {
            case let ring?:
                let task = Task<Void, Never> { [weak self] in
                    defer {
                        self?.failures.withLock { $0.recovering = false }
                        self?.lifecycle.withLock { current in current.recovery = nil }
                    }
                    do throws(RenderingError) {
                        try await ring.recoverFromFault()
                        self?.circuitBreaker.withLock { $0.reset() }
                        let wake = self?.lifecycle.withLock { current -> (@Sendable () -> Void)? in
                            current.pendingAttempt = true
                            return current.snapshot.isActive ? current.wakeLink : nil
                        }
                        wake?()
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

@MainActor public final class MetalSurfaceView<State: Equatable & Sendable>: NSView, CAMetalDisplayLinkDelegate {
    private enum Preparation {
        case pending(key: PreparationKey, task: Task<Void, Never>)
        case ready(key: PreparationKey, renderer: Renderer, library: PipelineLibrary?)
        case failed(key: PreparationKey, error: RenderingError)

        var key: PreparationKey {
            switch self {
            case .pending(let key, _), .ready(let key, _, _), .failed(let key, _): key
            }
        }
    }

    private struct MainCompletionJob: Sendable {
        let ticket: GPUSubmission
        let ring: FrameRing
        let session: ComputeEffectSession?
        let generation: UInt64
        let revision: UInt64
        let available: TimeInterval
        let presentation: MetalSurfaceConfiguration.Presentation
        let drawableID: Int
    }

    private struct MainPassJob: Sendable {
        let passes: [Pass]
        let renderer: Renderer
        let bundle: Bundle?
        let tick: SurfaceTick
        let ring: FrameRing
        let clock: SurfaceRenderClock
        let generation: UInt64
        let revision: UInt64
        let state: State?
        let presentation: MetalSurfaceConfiguration.Presentation
        let drawablePresentation: DrawablePresentation
        let transactional: Bool
        let gate: PresentationGate
    }

    private enum PresentationEvent: Sendable {
        case presented(generation: UInt64, timestamp: CFTimeInterval, drawableID: Int, state: State?, committed: Bool, presentation: MetalSurfaceConfiguration.Presentation)
        case cleared(generation: UInt64)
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
    private var windowObservation: WindowObservation?
    private var screenProfileObserver: NotificationCenter.ObservationToken?
    private var background: (id: UUID, delegate: BackgroundRenderDelegate<State>, runner: BackgroundRunnerHandle, mode: BackgroundExecutionMode)?
    private var hostState = SurfaceHostState()
    private var isSubmittingPasses = false
    private var clock = SurfaceRenderClock()
    private let requests = SurfacePresentationRequests()
    private var recovery: Task<Void, Never>?
    private var circuitBreaker: GPUCircuitBreaker
    private var pipelineError: RenderingError?
    private var presentationGeneration: UInt64 = 0
    private var lastPresentation: (order: (CFTimeInterval, Int), state: State?)?
    private var completionContinuation: AsyncStream<MainCompletionJob>.Continuation?
    private var completionDrainTask: Task<Void, Never>?
    private var passContinuation: AsyncStream<MainPassJob>.Continuation?
    private var passWorkerTask: Task<Void, Never>?
    private var presentationContinuation: AsyncStream<PresentationEvent>.Continuation?
    private var presentationTask: Task<Void, Never>?
    private var statusContinuation: AsyncStream<MetalSurfaceStatus>.Continuation?
    private var statusTask: Task<Void, Never>?
    fileprivate var onPresentation: (@MainActor @Sendable (State?) -> Void)?
    fileprivate var onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?
    public private(set) var metalLayer: CAMetalLayer?
    public private(set) var computeSession: ComputeEffectSession?
    public private(set) var capabilities: SurfaceCapabilities?
    public private(set) var status: MetalSurfaceStatus = .idle

    public var lastPipelineError: RenderingError? {
        switch background {
        case let active?: active.delegate.lastError
        case nil:
            switch preparation {
            case .failed(_, let error): error
            default: pipelineError
            }
        }
    }

    public var currentCircuitBreaker: GPUCircuitBreaker { background?.delegate.currentCircuitBreaker ?? circuitBreaker }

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
        startScopedWorkers()
        mountDrawableLayer()
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        onPresentation = nil
        onStatusChange = nil
        tearDown()
    }

    private func startScopedWorkers() {
        switch completionDrainTask {
        case nil:
            let (stream, continuation) = AsyncStream.makeStream(of: MainCompletionJob.self)
            completionContinuation = continuation
            completionDrainTask = Task<Void, Never> { @MainActor [weak self] in
                await stream.forEach { job in
                    let result = await Result { () async throws(RenderingError) in try await job.ticket.completion() }
                    self?.handleCompletion(result, job: job)
                }
            }
        case .some: ()
        }
        switch passWorkerTask {
        case nil:
            let (stream, continuation) = AsyncStream.makeStream(of: MainPassJob.self, bufferingPolicy: .bufferingNewest(1))
            passContinuation = continuation
            passWorkerTask = Task<Void, Never> { @MainActor [weak self] in await stream.forEach { job in await self?.executeMainPassJob(job) } }
        case .some: ()
        }
        switch presentationTask {
        case nil:
            let (stream, continuation) = AsyncStream.makeStream(of: PresentationEvent.self)
            presentationContinuation = continuation
            presentationTask = Task<Void, Never> { @MainActor [weak self] in await stream.forEach { event in self?.handlePresentationEvent(event) } }
        case .some: ()
        }
        switch statusTask {
        case nil:
            let (stream, continuation) = AsyncStream.makeStream(of: MetalSurfaceStatus.self, bufferingPolicy: .bufferingNewest(1))
            statusContinuation = continuation
            statusTask = Task<Void, Never> { @MainActor [weak self] in
                await stream.forEach { next in
                    switch self {
                    case let surface? where surface.status == next: surface.onStatusChange?(next)
                    default: ()
                    }
                }
            }
        case .some: ()
        }
    }

    private func stopScopedWorkers() {
        completionContinuation?.finish()
        completionContinuation = nil
        completionDrainTask?.cancel()
        completionDrainTask = nil
        passContinuation?.finish()
        passContinuation = nil
        passWorkerTask?.cancel()
        passWorkerTask = nil
        presentationContinuation?.finish()
        presentationContinuation = nil
        presentationTask?.cancel()
        presentationTask = nil
        statusContinuation?.finish()
        statusContinuation = nil
        statusTask?.cancel()
        statusTask = nil
    }

    // --- [LIFECYCLE]

    public func update(
        configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity, scheduling: MetalSurfaceScheduling<State>,
        pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        let previousConfig = self.configuration
        let previousContext = self.context
        let previousBudget = self.budget
        let previousActivity = self.renderActivity
        let previousScheduling = self.scheduling
        let previousPipelines = self.pipelines

        let requestChanged = previousConfig.presentation.isOnRequest && configuration.presentation.isOnRequest && previousConfig.presentation != configuration.presentation
        let ringDepthChanged = previousConfig.ringDepth != configuration.ringDepth
        let executionPolicyChanged = previousConfig.executionPolicy != configuration.executionPolicy
        let schedulingKindChanged = !Self.sameSchedulingKind(previousScheduling, scheduling)
        let contentChanged = Self.contentChanged(
            previousScheduling: previousScheduling, nextScheduling: scheduling, previousRevision: previousConfig.contentRevision, nextRevision: configuration.contentRevision)
        let contextChanged = previousContext.contentIdentity != context.contentIdentity || previousContext.interaction != context.interaction
        let preparationInputsChanged = previousPipelines != pipelines || schedulingKindChanged
        let budgetChanged = previousBudget != budget
        let activityChanged = previousActivity != renderActivity

        self.configuration = configuration
        requests.update(configuration.presentation)
        self.context = context
        clock = budget.isPaused ? clock.paused : clock
        self.budget = budget
        self.renderActivity = renderActivity
        self.scheduling = scheduling
        self.pipelines = pipelines

        switch configuration.frameBudgetSeconds {
        case previousConfig.frameBudgetSeconds: ()
        default:
            circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
            background?.delegate.updateBudget(configuration.frameBudgetSeconds)
        }

        let signatureChanged = configureLayer()
        switch ringDepthChanged {
        case true: rebuildFrameRingIfMounted()
        case false: ()
        }
        switch schedulingKindChanged || executionPolicyChanged {
        case true: stopScheduling()
        case false: ()
        }
        reconcilePreparation()
        switch requestChanged {
        case true:
            hostState.advanceGeneration()
            isSubmittingPasses = false
        case false: ()
        }

        let invalidatesDemand =
            contentChanged || contextChanged || signatureChanged || ringDepthChanged || preparationInputsChanged || budgetChanged || activityChanged || requestChanged
            || previousConfig.emptyFrame != configuration.emptyFrame
        syncScheduling(invalidatingDemand: invalidatesDemand)
    }

    public func requestRedraw() {
        switch scheduling {
        case .onDemand, .onDemandPasses, .session(.demand, _), .statefulSession(_, .demand, _):
            hostState.invalidateDemand()
            switch (preparation, pipelineError) {
            case (.failed, _), (_, .some):
                hostState.advanceGeneration()
                hostState.invalidateDemand()
                pipelineError = nil
                resetPreparation()
                syncScheduling(invalidatingDemand: true)
            default: armDemandFrame()
            }
        case .dedicatedPasses(_, _, _, .demand, _, _), .dedicatedSession(_, _, .demand, _): syncScheduling(invalidatingDemand: true)
        case .mainDisplayLink, .session(.display, _), .statefulSession(_, .display, _), .reflected, .dedicatedThread, .dedicatedSession(_, _, .display, _), .dedicatedPasses: ()
        }
    }

    public func tearDown() {
        windowObservation = nil
        screenProfileObserver = nil
        releaseDrawableLayer()
        stopScopedWorkers()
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
            windowObservation = nil
            screenProfileObserver = nil
            releaseDrawableLayer()
        default: ()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startScopedWorkers()
        switch unsafe window {
        case let window?:
            windowObservation = WindowObservation(for: window) { [weak self] event, _ in
                switch event {
                case .changedOcclusion, .miniaturized, .deminiaturized: self?.syncScheduling(invalidatingDemand: false)
                case .willClose:
                    self?.stopScheduling()
                    self?.publishStatus()
                case .changedScreen, .screenParametersChanged, .changedBackingProperties: self?.refreshDisplayCapabilities(invalidatingDemand: false)
                case .becameKey, .resignedKey:
                    let changed = self?.configureLayer() ?? false
                    self?.syncScheduling(invalidatingDemand: changed)
                default: ()
                }
            }
            screenProfileObserver = NotificationCenter.default.addObserver(of: window, for: NSWindow.DidChangeScreenProfileMessage.self) { [weak self] _ in
                self?.refreshDisplayCapabilities(invalidatingDemand: false)
            }
        case nil:
            windowObservation = nil
            screenProfileObserver = nil
        }
        refreshDisplayCapabilities(invalidatingDemand: false)
    }

    public override func viewDidHide() {
        super.viewDidHide()
        stopScheduling()
        publishStatus()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshDisplayCapabilities(invalidatingDemand: false)
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let resized = updateDrawableSize() == .resized
        refreshDisplayCapabilities(invalidatingDemand: resized)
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

    // --- [CLASSIFICATION]

    private static func sameSchedulingKind(_ lhs: MetalSurfaceScheduling<State>, _ rhs: MetalSurfaceScheduling<State>) -> Bool {
        switch (lhs, rhs) {
        case (.mainDisplayLink, .mainDisplayLink), (.onDemand, .onDemand), (.session, .session), (.statefulSession, .statefulSession), (.dedicatedThread, .dedicatedThread),
            (.dedicatedSession, .dedicatedSession), (.reflected, .reflected), (.onDemandPasses, .onDemandPasses), (.dedicatedPasses, .dedicatedPasses):
            true
        default: false
        }
    }

    private static func contentChanged(previousScheduling: MetalSurfaceScheduling<State>, nextScheduling: MetalSurfaceScheduling<State>, previousRevision: UInt64?, nextRevision: UInt64?) -> Bool {
        switch (previousRevision, nextRevision) {
        case (let previous?, let next?): return previous != next
        case (.some, nil), (nil, .some): return true
        case (nil, nil):
            let isOpaque = State.self == EmptySurfaceState.self
            return switch (previousScheduling, nextScheduling) {
            case (.onDemandPasses(let prev, let prevBundle, let prevRev?, _), .onDemandPasses(let next, let nextBundle, let nextRev?, _)):
                prevRev != nextRev || prevBundle != nextBundle || prev != next
            case (.onDemandPasses(let prev, let prevBundle, nil, _), .onDemandPasses(let next, let nextBundle, nil, _)): isOpaque || prevBundle != nextBundle || prev != next
            case (.dedicatedPasses(_, let prev, let prevBundle, let prevCadence, let prevRev?, _), .dedicatedPasses(_, let next, let nextBundle, let nextCadence, let nextRev?, _)):
                prevRev != nextRev || prevBundle != nextBundle || prev != next || prevCadence != nextCadence
            case (.dedicatedPasses(_, let prev, let prevBundle, let prevCadence, nil, _), .dedicatedPasses(_, let next, let nextBundle, let nextCadence, nil, _)):
                isOpaque || prevBundle != nextBundle || prev != next || prevCadence != nextCadence
            case (.statefulSession(let prev, let prevCadence, _), .statefulSession(let next, let nextCadence, _)): isOpaque || prev != next || prevCadence != nextCadence
            case (.dedicatedThread(_, let prev, _), .dedicatedThread(_, let next, _)): isOpaque || prev != next
            case (.dedicatedSession(_, let prev, let prevCadence, _), .dedicatedSession(_, let next, let nextCadence, _)): isOpaque || prev != next || prevCadence != nextCadence
            case (.session(let prevCadence, _), .session(let nextCadence, _)): isOpaque || prevCadence != nextCadence
            default: true
            }
        }
    }

    // --- [RENDERING]

    private var isAttachedToWindow: Bool { !isHiddenOrHasHiddenAncestor && (unsafe window != nil) }

    private var hasVisibleDrawable: Bool {
        isAttachedToWindow && hostState.drawableSize.width > 0 && hostState.drawableSize.height > 0 && (unsafe window?.occlusionState.contains(.visible) == true)
            && (unsafe window?.isMiniaturized == false)
    }

    private var canSubmit: Bool { hasVisibleDrawable && !renderActivity.isPaused && budget.permitsShaders && (!needsPreparation || prepared != nil) }

    private var needsPreparation: Bool {
        switch scheduling {
        case .reflected, .onDemandPasses, .dedicatedPasses: true
        case .mainDisplayLink, .onDemand, .session, .statefulSession, .dedicatedThread, .dedicatedSession: !pipelines.isEmpty
        }
    }

    private var desiredPreparationKey: PreparationKey? {
        switch (needsPreparation, frameRing?.device, metalLayer?.pixelFormat) {
        case (true, let device?, let format?): PreparationKey(deviceID: device.registryID, pixelFormat: format, pipelines: pipelines)
        default: nil
        }
    }

    private var prepared: (renderer: Renderer, library: PipelineLibrary?)? {
        switch (preparation, desiredPreparationKey) {
        case (.ready(let key, let renderer, let library), let desired?) where key == desired: (renderer, library)
        default: nil
        }
    }

    private var drawableContext: EffectContext {
        let scale = metalLayer?.contentsScale ?? 1
        return context.withTime(context.time, pixelLength: 1 / scale)
    }

    private var mainCadence: EffectPass.Cadence {
        switch (scheduling, configuration.presentation) {
        case (.onDemand, _), (.onDemandPasses, _), (.session(.demand, _), _), (.statefulSession(_, .demand, _), _), (_, .onRequest): .demand
        case (.mainDisplayLink, _), (.session(.display, _), _), (.statefulSession(_, .display, _), _), (.reflected, _): budget.isPaused ? .demand : .display
        case (.dedicatedThread, _), (.dedicatedSession, _), (.dedicatedPasses, _): .display
        }
    }

    private var desiredResidencyPolicy: ComputeEffectSession.ResidencyPolicy {
        switch (canSubmit, mainCadence, scheduling) {
        case (false, _, _): .dormant
        case (true, _, .dedicatedSession(_, _, .demand, _)), (true, _, .dedicatedPasses(_, _, _, .demand, _, _)): .onDemand
        case (true, .demand, .mainDisplayLink), (true, .demand, .onDemand), (true, .demand, .session), (true, .demand, .statefulSession), (true, .demand, .reflected), (true, .demand, .onDemandPasses):
            .onDemand
        case (true, _, _): budget.isPaused ? .dormant : .resident
        }
    }

    private func resolvedFrameRateRange() -> CAFrameRateRange {
        capabilities?.resolvedFrameRateRange(for: configuration, renderActivity: renderActivity, budget: budget) ?? configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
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
        let signatureChanged: Bool =
            switch metalLayer?.device {
            case let device?:
                {
                    let next = SurfaceCapabilities(device: device, screen: unsafe window?.screen)
                    switch capabilities {
                    case next:
                        _ = updateDrawableSize()
                        return false
                    default:
                        capabilities = next
                        return configureLayer()
                    }
                }()
            case nil:
                {
                    _ = updateDrawableSize()
                    return false
                }()
            }
        reconcilePreparation()
        syncScheduling(invalidatingDemand: invalidatingDemand || signatureChanged)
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
            statusContinuation?.yield(next)
        }
    }

    fileprivate func emitCurrentStatus() { statusContinuation?.yield(status) }

    private func processDisplayTick(_ tick: SurfaceTick) {
        switch tick.isStale {
        case true: return
        case false: ()
        }
        let cadence = mainCadence
        switch frameRing {
        case let ring? where canSubmit && recovery == nil && !isSubmittingPasses && tick.extent == hostState.drawableSize && requests.needsFrame(for: configuration.presentation):
            let hasCapacity = ring.inFlightCount < configuration.ringDepth.rawValue
            switch hasCapacity {
            case false:
                hostState.waitingForCapacity = true
                hostState.pendingAttempt = cadence == .demand ? true : hostState.pendingAttempt
            case true where clock.admits(tick, configuration: configuration) && (cadence == .demand ? hostState.needsDemandSubmission : circuitBreaker.shouldAttemptFrame()):
                let revision = hostState.demandRevision
                switch cadence {
                case .demand:
                    displayLink?.isPaused = true
                    hostState.pendingAttempt = false
                    hostState.waitingForCapacity = false
                case .display: hostState.waitingForCapacity = false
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
                        finishSubmission(ticket, clock: nextClock, on: ring, session: nil, tick: tick, revision: revision, presentation: configuration.presentation)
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
                        finishSubmission(ticket, clock: nextClock, on: ring, session: session, tick: tick, revision: revision, presentation: configuration.presentation)
                    case (.statefulSession(let state, _, let encoder), _):
                        let session = try activeSession(for: ring)
                        let nextDrawable = { tick.drawable }
                        let gate = PresentationGate()
                        let ticket = try ring.trySubmit(drawable: nextDrawable, presentation: configuration.drawablePresentation, label: "Effects.MetalSurface") { graph throws(RenderingError) in
                            try session.useResidency(in: graph)
                            let encoding = EffectLibrary.$prepared.withValue(prepared?.library) {
                                Result { () throws(RenderingError) in try encoder(&graph, tick.drawable, tick.extent, tick.presentation, state, context, budget, session) }
                            }
                            try encoding.get()
                            try tick.validate()
                            gate.markCommitted()
                            presentationObserver()?(state, tick.drawable, gate)
                        }
                        tick.present(ticket, transactionally: configuration.presentsWithTransaction)
                        finishSubmission(ticket, clock: nextClock, on: ring, session: session, tick: tick, revision: revision, presentation: configuration.presentation)
                    case (.reflected(let bundle, let passes), let renderer?):
                        let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                        try submit(passes(frame), using: renderer, bundle: bundle, tick: tick, on: ring, clock: nextClock, revision: revision)
                    case (.onDemandPasses(let state, let bundle, _, let passes), let renderer?):
                        let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                        try submit(passes(frame, state, context, budget), using: renderer, bundle: bundle, tick: tick, on: ring, clock: nextClock, revision: revision, state: state)
                    default: ()
                    }
                } catch { recordSubmissionFailure(error, on: ring, revision: revision) }
            case true: ()
            }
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

    @discardableResult private func configureLayer() -> Bool {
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
            let nextSignature = device.map { resolvedDevice in
                SurfaceDisplaySignature(
                    deviceID: resolvedDevice.registryID, pixelFormat: effectivePixels.drawablePixelFormat, colorSpace: effectivePixels.drawableColorSpace, dynamicRange: dynamicRange,
                    headroom: headroom, drawableAccess: configuration.drawableAccess, presentsWithTransaction: configuration.presentsWithTransaction, ringDepth: configuration.ringDepth,
                    contentsGravity: configuration.contentsGravity)
            }
            let changed = hostState.displaySignature != nextSignature
            switch changed {
            case true:
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.pixelFormat = effectivePixels.drawablePixelFormat
                layer.colorspace = effectivePixels.drawableColorSpace.cgColorSpace
                layer.wantsExtendedDynamicRangeContent = dynamicRange != .standard
                layer.preferredDynamicRange = dynamicRange.layerDynamicRange
                layer.contentsHeadroom = headroom
                layer.toneMapMode = dynamicRange == .standard ? .automatic : .ifSupported
                layer.presentsWithTransaction = configuration.presentsWithTransaction
                layer.framebufferOnly = configuration.drawableAccess == .renderAttachment
                layer.maximumDrawableCount = configuration.ringDepth.rawValue
                layer.contentsGravity = configuration.contentsGravity ?? .resize
                CATransaction.commit()
                hostState.displaySignature = nextSignature
            case false: ()
            }
            _ = updateDrawableSize()
            return changed
        case nil: return false
        }
    }

    private func rebuildFrameRingIfMounted() {
        switch (metalLayer, metalLayer?.device) {
        case (let layer?, let device?):
            stopScheduling()
            detachRingResources(layer: layer)
            do throws(RenderingError) {
                let ring = try FrameRing(device: device, depth: configuration.ringDepth, label: "Effects.MetalSurface")
                try ring.residency.attachLayer(layer, to: ring.commandQueue, owner: self, evictable: false)
                let session = try ComputeEffectSession(ring: ring, residencyPolicy: desiredResidencyPolicy, label: "Effects.MetalSurface.Session")
                frameRing = ring
                computeSession = session
                pipelineError = nil
            } catch {
                frameRing = nil
                computeSession = nil
                pipelineError = error
            }
            reconcilePreparation()
            publishStatus()
        default: ()
        }
    }

    private func detachRingResources(layer: CAMetalLayer?) {
        computeSession?.reset()
        computeSession?.detachFromRing()
        computeSession = nil
        switch (frameRing, layer) {
        case (let ring?, let layer?): ring.residency.detachLayer(layer, from: ring.commandQueue)
        default: ()
        }
        frameRing = nil
    }

    private func mountDrawableLayer() {
        let drawableLayer = CAMetalLayer()
        metalLayer = drawableLayer
        _ = configureLayer()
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
        let currentLayer = metalLayer
        detachRingResources(layer: currentLayer)
        currentLayer?.removeFromSuperlayer()
        metalLayer = nil
        hostState.drawableSize = .zero
        hostState.displaySignature = nil
        requests.reset()
        presentationGeneration &+= 1
        switch lastPresentation.take() {
        case .some: presentationContinuation?.yield(.cleared(generation: presentationGeneration))
        case nil: ()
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
        where layer.frame != bounds || layer.contentsScale != scale || hostState.drawableSize != pixels:
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = bounds
            layer.contentsScale = scale
            layer.drawableSize = pixels
            CATransaction.commit()
            hostState.drawableSize = pixels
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
        reconcilePreparation()
        startPreparation()
        computeSession?.setResidencyPolicy(desiredResidencyPolicy)
        let range = resolvedFrameRateRange()
        switch scheduling {
        case .mainDisplayLink, .session, .statefulSession, .reflected, .onDemand, .onDemandPasses:
            stopBackgroundRunner()
            switch (canSubmit, mainCadence) {
            case (false, _): stopMainDisplayLink()
            case (true, .demand):
                switch invalidatingDemand || displayLink == nil {
                case true: hostState.invalidateDemand()
                case false: ()
                }
                armDemandFrame()
            case (true, .display):
                hostState.pendingAttempt = false
                armDisplayLink(range: range, latency: resolvedFrameLatency(cadence: .display))
            }
        case .dedicatedThread(let stackSize, let state, let encoder):
            stopMainDisplayLink()
            syncBackgroundRunner(stackSize: stackSize, state: state, program: .direct(encoder), frameRateRange: range, cadence: .display, invalidatingFrame: invalidatingDemand)
        case .dedicatedSession(let stackSize, let state, let cadence, let encoder):
            stopMainDisplayLink()
            syncBackgroundRunner(stackSize: stackSize, state: state, program: .session(encoder), frameRateRange: range, cadence: cadence, invalidatingFrame: invalidatingDemand)
        case .dedicatedPasses(let stackSize, let state, let bundle, let cadence, _, let passes):
            stopMainDisplayLink()
            switch prepared?.renderer {
            case let renderer?:
                syncBackgroundRunner(stackSize: stackSize, state: state, program: .passes(renderer, bundle, passes), frameRateRange: range, cadence: cadence, invalidatingFrame: invalidatingDemand)
            case nil: stopBackgroundRunner()
            }
        }
        publishStatus()
    }

    private func reconcilePreparation() {
        switch (preparation, desiredPreparationKey) {
        case (let current?, let desired?) where current.key == desired: ()
        case (.some, _): resetPreparation()
        case (nil, _): ()
        }
    }

    private func startPreparation() {
        switch (desiredPreparationKey, preparation, frameRing) {
        case (let key?, nil, let ring?):
            let pipelines = key.pipelines
            let format = key.pixelFormat
            preparation = .pending(
                key: key,
                task: Task<Void, Never> { @MainActor [weak self, device = ring.device] in
                    let result = await Result { () async throws(RenderingError) in try await EffectLibrary.prepare(pipelines, device: device, format: format) }
                    switch (self, Task.isCancelled, result) {
                    case (let surface?, false, .success(let prepared)) where surface.desiredPreparationKey == key:
                        surface.preparation = .ready(key: key, renderer: prepared.renderer, library: prepared.library)
                        surface.syncScheduling(invalidatingDemand: true)
                    case (let surface?, false, .failure(let error)) where surface.desiredPreparationKey == key:
                        surface.preparation = .failed(key: key, error: error)
                        surface.publishStatus()
                    default: ()
                    }
                })
        default: ()
        }
    }

    private func resetPreparation() {
        switch preparation.take() {
        case .pending(_, let task): task.cancel()
        default: ()
        }
    }

    private func armDemandFrame() {
        switch (mainCadence, frameRing) {
        case (.demand, let ring?)
        where hostState.needsDemandSubmission && requests.needsFrame(for: configuration.presentation) && canSubmit && ring.inFlightCount < configuration.ringDepth.rawValue && !isSubmittingPasses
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

    private func resolvedBackgroundMode(requestedStackSize: Int) -> BackgroundExecutionMode {
        let clampedRequested = max(MetalSurfaceRenderThread.minimumStackSize, requestedStackSize)
        return switch configuration.executionPolicy {
        case .dedicatedThread(let configuredStack): .dedicatedThread(stackSize: max(MetalSurfaceRenderThread.minimumStackSize, max(configuredStack, clampedRequested)))
        case .sharedRunLoop(let maxTicks):
            clampedRequested == MetalSurfaceRenderThread.defaultStackSize ? .sharedRunLoop(maxTicksPerTurn: max(1, maxTicks)) : .dedicatedThread(stackSize: clampedRequested)
        }
    }

    private func syncBackgroundRunner(
        stackSize: Int, state: State, program: BackgroundRenderSnapshot<State>.Program, frameRateRange: CAFrameRateRange, cadence: EffectPass.Cadence, invalidatingFrame: Bool
    ) {
        let mode = resolvedBackgroundMode(requestedStackSize: stackSize)
        switch background {
        case let active? where active.mode != mode: stopBackgroundRunner()
        default: ()
        }
        let snapshot = BackgroundRenderSnapshot(
            state: state, context: drawableContext, budget: budget, renderActivity: renderActivity, configuration: configuration, visibleExtent: canSubmit ? hostState.drawableSize : nil,
            preparedLibrary: prepared?.library, cadence: cadence, nominalInterval: nominalFrameInterval, program: program, observePresentation: presentationObserver())
        let latency = resolvedFrameLatency(cadence: cadence)
        let playback: DisplayLinkPlayback = snapshot.isActive ? .playing(range: frameRateRange, latency: latency) : .paused
        switch (background, metalLayer, frameRing, playback) {
        case (let active?, _, _, _):
            let needsFrame = active.delegate.update(snapshot, invalidatingFrame: invalidatingFrame)
            active.runner.update(needsFrame ? playback : .paused)
        case (nil, let layer?, let ring?, .playing):
            do throws(RenderingError) {
                let session = try activeSession(for: ring)
                let id = UUID()
                let scheduler: SharedTickScheduler? =
                    switch mode {
                    case .sharedRunLoop: SharedDisplayLinkRunLoop.shared.scheduler
                    case .dedicatedThread: nil
                    }
                let handler = BackgroundRenderDelegate(id: id, snapshot: snapshot, frameRing: ring, session: session, requests: requests, scheduler: scheduler)
                let factory = DisplayLinkFactory(layer: layer, delegate: handler)
                let handle: BackgroundRunnerHandle =
                    switch mode {
                    case .sharedRunLoop:
                        {
                            let shared = SharedDisplayLinkRunLoop.shared
                            shared.register(id: id, factory: factory, playback: playback)
                            return .shared(id: id, loop: shared)
                        }()
                    case .dedicatedThread(let resolvedStack):
                        {
                            let runner = DedicatedDisplayLinkRunner(stackSize: resolvedStack, displayLink: factory.make())
                            runner.update(playback)
                            return .dedicated(runner)
                        }()
                    }
                handler.setWakeAction(handle.wakeAction)
                background = (id, handler, handle, mode)
            } catch { pipelineError = error }
        default: ()
        }
    }

    private func stopScheduling() {
        stopMainDisplayLink()
        stopBackgroundRunner()
        computeSession?.endResidency()
    }

    private func stopMainDisplayLink() {
        hostState.advanceGeneration()
        clock = clock.paused
        isSubmittingPasses = false
        recovery?.cancel()
        recovery = nil
        switch displayLink.take() {
        case let link?:
            link.isPaused = true
            link.invalidate()
        case nil: ()
        }
    }

    private func stopBackgroundRunner() {
        switch background.take() {
        case let active?:
            active.delegate.stop()
            active.runner.stop()
        case nil: ()
        }
    }

    // --- [PRESENTATION]

    private func presentationObserver() -> (@Sendable (State?, any CAMetalDrawable, PresentationGate) -> Void)? {
        let origin = presentationGeneration
        let presentation = configuration.presentation
        let continuation = presentationContinuation
        switch (scheduling, onPresentation, presentation, continuation) {
        case (.onDemand, _, _, let continuation?), (.onDemandPasses, _, _, let continuation?), (.session(.demand, _), _, _, let continuation?),
            (.statefulSession(_, .demand, _), _, _, let continuation?), (.dedicatedSession(_, _, .demand, _), _, _, let continuation?),
            (.dedicatedPasses(_, _, _, .demand, _, _), _, _, let continuation?), (_, .some, _, let continuation?), (_, _, .onRequest, let continuation?):
            return { @Sendable state, drawable, gate in
                drawable.addPresentedHandler { presented in
                    continuation.yield(
                        .presented(generation: origin, timestamp: presented.presentedTime, drawableID: presented.drawableID, state: state, committed: gate.isCommitted, presentation: presentation))
                }
            }
        default: return nil
        }
    }

    private func handlePresentationEvent(_ event: PresentationEvent) {
        switch event {
        case .cleared(let origin) where origin == presentationGeneration && lastPresentation == nil: onPresentation?(nil)
        case .presented(let origin, let timestamp, let drawableID, let state, let committed, let presentation) where origin == presentationGeneration:
            let order = (timestamp, drawableID)
            switch timestamp {
            case 0 where committed && lastPresentation.map({ $0.order.1 < order.1 }) != false:
                switch configuration.presentation {
                case .immediate, .afterMinimumDuration:
                    switch (background, budget.isPaused, configuration.emptyFrame) {
                    case (.some, true, .clear): syncScheduling(invalidatingDemand: true)
                    default: requestRedraw()
                    }
                case .onRequest where configuration.presentation == presentation:
                    requests.record(false, drawableID: order.1, for: presentation)
                    syncScheduling(invalidatingDemand: true)
                case .onRequest: ()
                }
            case let time where time > 0 && time.isFinite && lastPresentation.map({ $0.order < order }) != false:
                let previous = lastPresentation?.state
                lastPresentation = (order, state)
                switch (previous, state) {
                case (_, nil): ()
                case (let previous?, _) where previous == state: ()
                case (_, let state?): onPresentation?(state)
                }
            default: ()
            }
        default: ()
        }
    }

    // --- [SUBMISSION]

    private func submit(
        _ passes: [Pass], using renderer: Renderer, bundle: Bundle?, tick: SurfaceTick, on ring: FrameRing, clock: SurfaceRenderClock, revision: UInt64, state: State? = nil
    ) throws(RenderingError) {
        let presentation = configuration.presentation
        let drawablePresentation = configuration.drawablePresentation
        let transactionally = configuration.presentsWithTransaction
        let gate = PresentationGate()
        switch (passes.first, configuration.emptyFrame) {
        case (nil, .skip):
            hostState.submittedRevision = revision
            hostState.completion = .completed(revision: revision)
        case (nil, .clear):
            let ticket = try tick.clear(
                on: ring, presentation: drawablePresentation, validate: tick.validate,
                observePresentation: { [self] in
                    gate.markCommitted()
                    presentationObserver()?(state, tick.drawable, gate)
                })
            tick.present(ticket, transactionally: transactionally)
            finishSubmission(ticket, clock: clock, on: ring, session: nil, tick: tick, revision: revision, presentation: presentation)
        case (.some, _):
            let generation = hostState.generation
            isSubmittingPasses = true
            presentationObserver()?(state, tick.drawable, gate)
            let job = MainPassJob(
                passes: passes, renderer: renderer, bundle: bundle, tick: tick, ring: ring, clock: clock, generation: generation, revision: revision, state: state, presentation: presentation,
                drawablePresentation: drawablePresentation, transactional: transactionally, gate: gate)
            passContinuation?.yield(job)
        }
    }

    private func executeMainPassJob(_ job: MainPassJob) async {
        switch hostState.generation == job.generation && frameRing === job.ring {
        case false:
            isSubmittingPasses = false
            return
        case true: ()
        }
        let result = await Result { () async throws(RenderingError) in
            try await job.renderer.submit(
                job.passes, on: job.ring, bundle: job.bundle, drawable: job.tick.drawable, presentation: job.drawablePresentation, label: "Effects.MetalSurface", validate: job.tick.validate)
        }
        switch hostState.generation == job.generation && frameRing === job.ring {
        case true:
            isSubmittingPasses = false
            switch result {
            case .success(let ticket) where !job.transactional || !Task.isCancelled:
                job.gate.markCommitted()
                job.tick.present(ticket, transactionally: job.transactional)
                finishSubmission(ticket, clock: job.clock, on: job.ring, session: nil, tick: job.tick, revision: job.revision, presentation: job.presentation)
            case .success: recordSubmissionFailure(.init(.cancelled), on: job.ring, revision: job.revision)
            case .failure(let error): recordSubmissionFailure(error, on: job.ring, revision: job.revision)
            }
            armDemandFrame()
        case false: ()
        }
    }

    private func finishSubmission(
        _ ticket: GPUSubmission?, clock: SurfaceRenderClock, on ring: FrameRing, session: ComputeEffectSession?, tick: SurfaceTick, revision: UInt64,
        presentation: MetalSurfaceConfiguration.Presentation
    ) {
        switch ticket {
        case let ticket?:
            let drawableID = tick.drawable.drawableID
            requests.record(true, drawableID: drawableID, for: presentation)
            self.clock = clock
            hostState.submittedRevision = revision
            hostState.completion = .pending(revision: revision)
            let job = MainCompletionJob(
                ticket: ticket, ring: ring, session: session, generation: hostState.generation, revision: revision, available: tick.gpuTime, presentation: presentation, drawableID: drawableID)
            completionContinuation?.yield(job)
        case nil:
            hostState.waitingForCapacity = true
            hostState.pendingAttempt = mainCadence == .demand
            armDemandFrame()
        }
    }

    private func handleCompletion(_ result: Result<GPUCommitMetrics, RenderingError>, job: MainCompletionJob) {
        switch frameRing === job.ring {
        case true:
            switch result {
            case .failure:
                requests.record(false, drawableID: job.drawableID, for: job.presentation)
                switch hostState.generation == job.generation {
                case true: hostState.completion = .failed(revision: job.revision)
                case false: ()
                }
            case .success:
                switch (hostState.generation == job.generation, hostState.completion) {
                case (true, .pending(job.revision)): hostState.completion = .completed(revision: job.revision)
                default: ()
                }
            }
            switch hostState.generation == job.generation {
            case true: recordResult(result, on: job.ring, available: job.available)
            case false: ()
            }
            let wokeForCapacity = hostState.waitingForCapacity && job.ring.inFlightCount < configuration.ringDepth.rawValue
            hostState.waitingForCapacity = false
            switch (mainCadence, wokeForCapacity) {
            case (.demand, _): armDemandFrame()
            case (.display, true) where canSubmit: armDisplayLink(range: resolvedFrameRateRange(), latency: resolvedFrameLatency(cadence: .display))
            default: ()
            }
        case false: ()
        }
    }

    private func recordSubmissionFailure(_ error: RenderingError, on ring: FrameRing, revision: UInt64) {
        switch error.reason {
        case .cancelled:
            hostState.pendingAttempt = mainCadence == .demand
            armDemandFrame()
        default:
            hostState.completion = .failed(revision: revision)
            recordResult(.failure(error), on: ring)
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
            switch (ring.faultedSubmissionID, recovery, hostState.canAttemptRecovery) {
            case (.some, nil, true):
                let generation = hostState.generation
                hostState.recoveredGeneration = generation
                recovery = Task<Void, Never> { @MainActor [weak self] in
                    let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                    switch self {
                    case let surface? where surface.hostState.generation == generation:
                        surface.recovery = nil
                        switch result {
                        case .success:
                            surface.pipelineError = nil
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
        host = MetalSurfaceHost(
            configuration: configuration, scheduling: scheduling, authoredColors: authoredColors, pipelines: pipelines, onPresentation: onPresentation, statusHandler: onStatusChange)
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
        let budget = policy.budget(isVisible: true, cadence: scheduling.requestedCadence)
        let surface = MetalSurfaceView(scheduling: scheduling, configuration: configuration, context: effectContext, budget: budget, renderActivity: policy.effectiveActivity, pipelines: pipelines)
        surface.onPresentation = onPresentation
        surface.onStatusChange = statusHandler
        surface.emitCurrentStatus()
        return surface
    }

    func updateNSView(_ nsView: MetalSurfaceView<State>, context: Context) {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, authoredColors: authoredColors)
        let budget = policy.budget(isVisible: true, cadence: scheduling.requestedCadence)
        nsView.onPresentation = onPresentation
        nsView.onStatusChange = statusHandler
        nsView.update(configuration: configuration, context: effectContext, budget: budget, renderActivity: policy.effectiveActivity, scheduling: scheduling, pipelines: pipelines)
    }

    static func dismantleNSView(_ nsView: MetalSurfaceView<State>, coordinator _: ()) { nsView.tearDown() }
}

extension MetalSurface where State == EmptySurfaceState {
    public init(
        bundle: Bundle? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), revision: UInt64? = nil,
        @PassBuilder passes: @escaping @MainActor @Sendable (Frame) throws(RenderingError) -> [Pass]
    ) { self.init(scheduling: .reflected(bundle: bundle, passes: passes), configuration: configuration.with { $0.contentRevision = revision ?? $0.contentRevision }) }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [], revision: UInt64? = nil,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void
    ) {
        let scheduling: MetalSurfaceScheduling<State> =
            switch cadence {
            case .display: .mainDisplayLink(encoder: encoder)
            case .demand: .onDemand(encoder: encoder)
            }
        self.init(scheduling: scheduling, configuration: configuration.with { $0.contentRevision = revision ?? $0.contentRevision }, pipelines: pipelines)
    }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [], revision: UInt64? = nil,
        sessionEncoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void
    ) { self.init(scheduling: .session(cadence: cadence, encoder: sessionEncoder), configuration: configuration.with { $0.contentRevision = revision ?? $0.contentRevision }, pipelines: pipelines) }
}
