public import Foundation
@unsafe @preconcurrency internal import Metal
internal import MetalFX
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceRenderClock: Sendable {
    private var elapsed: Double = 0
    private var previousPresentation: Double?
    private var lastSubmission: Double?

    var paused: Self {
        var copy = self
        copy.previousPresentation = nil
        return copy
    }

    func admits(presentation: CFTimeInterval, configuration: MetalSurfaceConfiguration, pacing: FramePacing? = nil) -> Bool {
        let interval = configuration.minimumPresentationInterval.isFinite ? max(0, configuration.minimumPresentationInterval) : 0
        let tolerance = min(0.0005, interval * 0.05)
        return pacing?.admits(presentation, after: lastSubmission) != false && lastSubmission.map { previous in presentation - previous + tolerance >= interval } ?? true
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

    func advancing(
        to tick: SurfaceTick, context: EffectContext, configuration: MetalSurfaceConfiguration, budget: EffectBudget, nominalInterval: TimeInterval? = nil
    ) -> (clock: Self, context: EffectContext) {
        advancing(presentation: tick.presentation, deadline: tick.deadline, context: context, configuration: configuration, budget: budget, nominalInterval: nominalInterval)
    }
}

struct SurfaceTick: Sendable {
    private enum Target { case scene }

    let drawable: any CAMetalDrawable
    let presentation: CFTimeInterval
    let deadline: CFTimeInterval

    init(_ update: CAMetalDisplayLink.Update) {
        drawable = update.drawable
        presentation = update.targetPresentationTimestamp
        deadline = update.targetTimestamp
    }

    var extent: CGSize { CGSize(width: drawable.texture.width, height: drawable.texture.height) }
    var isStale: Bool { deadline - CACurrentMediaTime() <= 0 }

    func frame(
        at time: Double, drawing size: CGSize, by renderer: Renderer, on ring: FrameRing, upscaling mode: MTLFXSpatialScalerColorProcessingMode
    ) throws(RenderingError) -> (frame: Frame, finish: [Pass]) {
        let whole = renderer.frame(for: drawable.texture, at: time, on: ring)
        switch size {
        case extent: return (whole, [])
        default:
            let scene = try whole.history(Target.scene, size: MTLSize(width: Int(size.width), height: Int(size.height), depth: 1))
            return (renderer.frame(for: scene, at: time, on: ring), [.upscale(scene, to: drawable.texture, mode: mode)])
        }
    }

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

struct SurfaceCompletion: Sendable {
    let ticket: GPUSubmission
    let ring: FrameRing
    let session: ComputeEffectSession?
    let attempt: SurfaceAttempt
    let encoded: TimeInterval
}
