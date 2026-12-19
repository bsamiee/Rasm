public import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import Synchronization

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

struct SurfaceRenderClock: Sendable {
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

    func admits(_ tick: SurfaceTick, configuration: MetalSurfaceConfiguration) -> Bool { admits(presentation: tick.presentation, configuration: configuration) }

    func advancing(
        to tick: SurfaceTick, context: EffectContext, configuration: MetalSurfaceConfiguration, budget: EffectBudget, nominalInterval: TimeInterval? = nil
    ) -> (clock: Self, context: EffectContext) {
        advancing(presentation: tick.presentation, deadline: tick.deadline, context: context, configuration: configuration, budget: budget, nominalInterval: nominalInterval)
    }
}

struct SurfaceTick: Sendable {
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

    func present(transactionally: Bool) {
        let present = { drawable.present() }
        let inTransaction = {
            CATransaction.begin()
            defer { CATransaction.commit() }
            present()
        }
        (transactionally ? inTransaction : present)()
    }

    func submit(
        on ring: FrameRing, library: PipelineLibrary?, label: String, validate: () throws(RenderingError) -> Void, encode: (inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) -> GPUSubmission? {
        let nextDrawable = { drawable }
        return try ring.trySubmit(drawable: nextDrawable, presentation: .manual, label: label) { graph throws(RenderingError) in
            try validate()
            let result = EffectLibrary.$prepared.withValue(library) { Result { () throws(RenderingError) in try encode(&graph) } }
            try result.get()
            try validate()
        }
    }

    func clear(on ring: FrameRing, validate: () throws(RenderingError) -> Void) throws(RenderingError) -> GPUSubmission? {
        let label = "Clear drawable"
        return try submit(on: ring, library: nil, label: label, validate: validate) { graph throws(RenderingError) in
            try graph.renderPass(descriptor: .color(drawable.texture, load: .clear), label: label) { _ in }
        }
    }
}

struct SurfaceDemand: Sendable {
    private(set) var revision: UInt64 = 0
    private var accepted: SurfaceAttempt?

    var needsFrame: Bool { accepted == nil }

    mutating func invalidate() {
        revision &+= 1
        accepted = nil
    }

    mutating func accept(_ attempt: SurfaceAttempt) { accepted = attempt.revision == revision ? attempt : accepted }

    @discardableResult mutating func retry(_ attempt: SurfaceAttempt) -> Bool {
        switch accepted === attempt {
        case true:
            accepted = nil
            return true
        case false: return false
        }
    }
}

struct SurfaceCompletion: Sendable {
    let ticket: GPUSubmission
    let ring: FrameRing
    let session: ComputeEffectSession?
    let attempt: SurfaceAttempt
    let available: TimeInterval
}

// --- [SERVICES] ------------------------------------------------------------------------

final class SurfaceAttempt: Sendable {
    let generation: UInt64
    let revision: UInt64
    private let invalidated = Atomic(false)

    init(generation: UInt64, revision: UInt64) { (self.generation, self.revision) = (generation, revision) }

    func invalidate() { invalidated.store(true, ordering: .releasing) }

    var isValid: Bool { !invalidated.load(ordering: .acquiring) }

    func validate(_ tick: SurfaceTick, for presentation: MetalSurfaceConfiguration.Presentation, requests: SurfacePresentationRequests) throws(RenderingError) {
        switch tick.deadline {
        case let deadline where deadline > CACurrentMediaTime() && isValid && !Task.isCancelled && requests.needsFrame(for: presentation): ()
        default: throw .init(.cancelled)
        }
    }
}

final class SurfacePresentationRequests: Sendable {
    private let state = Mutex<(presentation: MetalSurfaceConfiguration.Presentation, attempt: SurfaceAttempt?)>((.immediate, nil))

    func update(_ presentation: MetalSurfaceConfiguration.Presentation) {
        let presentation = presentation.normalized
        state.withLock { current in current = current.presentation == presentation ? current : (presentation, nil) }
    }

    func claim(_ attempt: SurfaceAttempt, during encoding: SurfaceAttempt?, tick: SurfaceTick, for presentation: MetalSurfaceConfiguration.Presentation) -> SurfaceAttempt? {
        encoding === attempt && !tick.isStale && !Task.isCancelled && needsFrame(for: presentation, claiming: attempt) ? attempt : nil
    }

    func needsFrame(for presentation: MetalSurfaceConfiguration.Presentation, claiming attempt: SurfaceAttempt? = nil) -> Bool {
        let presentation = presentation.normalized
        return state.withLock { current in
            switch (current.presentation == presentation, presentation, current.attempt) {
            case (true, .immediate, _), (true, .afterMinimumDuration, _): return true
            case (true, .onRequest(.some), nil):
                current.attempt = attempt
                return true
            default: return false
            }
        }
    }

    @discardableResult func retry(_ attempt: SurfaceAttempt) -> Bool {
        state.withLock { current in
            switch current.attempt === attempt {
            case true:
                current.attempt = nil
                return true
            case false: return false
            }
        }
    }

    func reset() { state.withLock { $0.attempt = nil } }
}
