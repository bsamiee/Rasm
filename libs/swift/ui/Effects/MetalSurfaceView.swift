public import AppKit
internal import Concurrency
public import Foundation
public import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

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

private struct SurfaceHostState: Sendable {
    var generation: UInt64 = 0
    var drawableSize: CGSize = .zero
    var displaySignature: SurfaceDisplaySignature?
    var demand = SurfaceDemand()
    var encoding: SurfaceAttempt?
    var waitingForCapacity = false
    var recoveredGeneration: UInt64?

    mutating func advanceGeneration() {
        generation &+= 1
        encoding.take()?.invalidate()
        waitingForCapacity = false
        demand.invalidate()
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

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

    private struct MainPassJob: Sendable {
        let passes: [Pass]
        let renderer: Renderer
        let bundle: Bundle?
        let state: State?
        let tick: SurfaceTick
        let ring: FrameRing
        let clock: SurfaceRenderClock
        let configuration: MetalSurfaceConfiguration
        let attempt: SurfaceAttempt
    }

    private enum PresentationEvent: Sendable {
        case presented(layer: UInt64, timestamp: CFTimeInterval, drawableID: Int, state: State?, attempt: SurfaceAttempt)
        case cleared(layer: UInt64)
        case statusChanged(background: UUID)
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
    private var background: (id: UUID, delegate: BackgroundRenderDelegate<State>, loop: DisplayLinkLoop, mode: MetalSurfaceExecutionPolicy)?
    private var hostState = SurfaceHostState()
    private var clock = SurfaceRenderClock()
    private let requests = SurfacePresentationRequests()
    private var recovery: (id: UUID, task: Task<Void, Never>)?
    private var circuitBreaker: GPUCircuitBreaker
    private var pipelineError: RenderingError?
    private var presentationGeneration: UInt64 = 0
    private var lastPresentation: (order: (CFTimeInterval, Int), state: State?)?
    private var completionContinuation: AsyncStream<SurfaceCompletion>.Continuation?
    private var completionDrainTask: Task<Void, Never>?
    private var passContinuation: AsyncStream<MainPassJob>.Continuation?
    private var passWorkerTask: Task<Void, Never>?
    private var presentationContinuation: AsyncStream<PresentationEvent>.Continuation?
    private var presentationTask: Task<Void, Never>?
    private var statusContinuation: AsyncStream<MetalSurfaceStatus>.Continuation?
    private var statusTask: Task<Void, Never>?
    var onPresentation: (@MainActor @Sendable (State?) -> Void)?
    var onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?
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
            let (stream, continuation) = AsyncStream.makeStream(of: SurfaceCompletion.self)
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

        let presentationChanged = previousConfig.presentation.normalized != configuration.presentation.normalized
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
        default: circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
        }

        let signatureChanged = configureLayer()
        switch (ringDepthChanged, schedulingKindChanged || executionPolicyChanged) {
        case (true, _): rebuildFrameRingIfMounted()
        case (false, true): stopScheduling()
        case (false, false): ()
        }
        let invalidatesDemand = contentChanged || contextChanged || preparationInputsChanged || budgetChanged || activityChanged || previousConfig.emptyFrame != configuration.emptyFrame
        syncScheduling(invalidatingDemand: invalidatesDemand, invalidatingPresentation: signatureChanged || presentationChanged || preparationInputsChanged)
    }

    public func requestRedraw() {
        switch (cadence, scheduling.isBackground, preparation, pipelineError) {
        case (.display, _, _, _): ()
        case (.demand, false, .failed, _), (.demand, false, _, .some):
            pipelineError = nil
            resetPreparation()
            syncScheduling(invalidatingDemand: true, invalidatingPresentation: true)
        case (.demand, _, _, _): syncScheduling(invalidatingDemand: true)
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
        updateDrawableSize { syncScheduling(invalidatingPresentation: true) }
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
                    self?.syncScheduling(invalidatingPresentation: changed)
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
        refreshDisplayCapabilities(invalidatingDemand: updateDrawableSize())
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
            case let current? where ObjectIdentifier(current) == origin && !tick.isStale: processDisplayTick(tick)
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

    private var cadence: EffectPass.Cadence { configuration.presentation.isOnRequest || budget.isPaused ? .demand : scheduling.requestedCadence }

    private var desiredResidencyPolicy: ComputeEffectSession.ResidencyPolicy {
        switch (canSubmit, cadence) {
        case (false, _): .dormant
        case (true, .demand): .onDemand
        case (true, .display): .resident
        }
    }

    private var playback: DisplayLinkLoop.Playback {
        let range =
            capabilities?.resolvedFrameRateRange(for: configuration, renderActivity: renderActivity, budget: budget)
            ?? configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        let latency =
            capabilities?.resolvedFrameLatency(for: configuration, cadence: cadence) ?? Float(cadence == .demand || configuration.presentsWithTransaction ? 1 : configuration.ringDepth.rawValue)
        return .init(range: range, latency: latency)
    }

    private var nominalFrameInterval: TimeInterval? {
        let range = playback.range
        let rate = Double(range.preferred ?? range.maximum)
        return rate > 0 ? 1 / rate : capabilities?.display.minimumRefreshInterval
    }

    private func refreshDisplayCapabilities(invalidatingDemand: Bool = false) {
        let signatureChanged: Bool =
            switch metalLayer?.device {
            case let device?:
                {
                    let next = SurfaceCapabilities(device: device, screen: unsafe window?.screen)
                    switch capabilities {
                    case next: return updateDrawableSize()
                    default:
                        capabilities = next
                        return configureLayer()
                    }
                }()
            case nil: updateDrawableSize()
            }
        reconcilePreparation()
        syncScheduling(invalidatingPresentation: invalidatingDemand || signatureChanged)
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

    func emitCurrentStatus() { statusContinuation?.yield(status) }

    private func processDisplayTick(_ tick: SurfaceTick) {
        let cadence = cadence
        switch frameRing {
        case let ring? where canSubmit && recovery == nil && hostState.encoding == nil && tick.extent == hostState.drawableSize && requests.needsFrame(for: configuration.presentation):
            switch ring.inFlightCount {
            case configuration.ringDepth.rawValue...:
                hostState.waitingForCapacity = true
                displayLink?.isPaused = true
            case _ where clock.admits(tick, configuration: configuration) && (cadence == .demand ? hostState.demand.needsFrame : circuitBreaker.shouldAttemptFrame()):
                let attempt = SurfaceAttempt(generation: hostState.generation, revision: hostState.demand.revision)
                let configuration = configuration
                hostState.encoding = attempt
                hostState.waitingForCapacity = false
                displayLink?.isPaused = cadence == .demand
                let (nextClock, context) = clock.advancing(to: tick, context: drawableContext, configuration: configuration, budget: budget, nominalInterval: nominalFrameInterval)
                do throws(RenderingError) {
                    @MainActor func submitFrame(state: State? = nil, session: ComputeEffectSession? = nil, encode: (inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
                        let validate = { [requests] () throws(RenderingError) in try attempt.validate(tick, for: configuration.presentation, requests: requests) }
                        let ticket = try tick.submit(
                            on: ring, library: prepared?.library, label: "Effects.MetalSurface", validate: validate,
                            encode: { graph throws(RenderingError) in
                                try session?.useResidency(in: graph)
                                try encode(&graph)
                            })
                        finishSubmission(ticket, state: state, tick: tick, ring: ring, session: session, clock: nextClock, configuration: configuration, attempt: attempt)
                    }
                    switch (scheduling, prepared?.renderer) {
                    case (.mainDisplayLink(let encoder), _), (.onDemand(let encoder), _):
                        try submitFrame { graph throws(RenderingError) in try encoder(&graph, tick.drawable, tick.extent, tick.presentation, context, budget) }
                    case (.session(_, let encoder), _):
                        let session = try activeSession(for: ring)
                        try submitFrame(session: session) { graph throws(RenderingError) in try encoder(&graph, tick.drawable, tick.extent, tick.presentation, context, budget, session) }
                    case (.statefulSession(let state, _, let encoder), _):
                        let session = try activeSession(for: ring)
                        try submitFrame(state: state, session: session) { graph throws(RenderingError) in
                            try encoder(&graph, tick.drawable, tick.extent, tick.presentation, state, context, budget, session)
                        }
                    case (.reflected(let bundle, let passes), let renderer?):
                        let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                        try submit(
                            MainPassJob(passes: passes(frame), renderer: renderer, bundle: bundle, state: nil, tick: tick, ring: ring, clock: nextClock, configuration: configuration, attempt: attempt)
                        )
                    case (.onDemandPasses(let state, let bundle, _, let passes), let renderer?):
                        let frame = renderer.frame(for: tick.drawable.texture, at: context.time, on: ring)
                        try submit(
                            MainPassJob(
                                passes: passes(frame, state, context, budget), renderer: renderer, bundle: bundle, state: state, tick: tick, ring: ring, clock: nextClock, configuration: configuration,
                                attempt: attempt))
                    default: finishAttempt(attempt)
                    }
                } catch { recordSubmissionFailure(error, on: ring, attempt: attempt) }
            default: ()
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
            (changed ? layer : nil).map { layer in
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
            }
            let resized = updateDrawableSize()
            return changed || resized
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
        case .some: presentationContinuation?.yield(.cleared(layer: presentationGeneration))
        case nil: ()
        }
        publishStatus()
    }

    @discardableResult private func updateDrawableSize(onResize: () -> Void = {}) -> Bool {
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
            onResize()
            return true
        default: return false
        }
    }

    private func syncScheduling(invalidatingDemand: Bool = false, invalidatingPresentation: Bool = false) {
        switch (metalLayer, budget.permitsShaders) {
        case (nil, true) where isAttachedToWindow: mountDrawableLayer()
        case (.some, false): releaseDrawableLayer()
        default: ()
        }
        switch (preparation, invalidatingDemand || invalidatingPresentation) {
        case (.failed, true): resetPreparation()
        default: ()
        }
        reconcilePreparation()
        startPreparation()
        computeSession?.setResidencyPolicy(desiredResidencyPolicy)
        func runBackground(stackSize: Int, state: State, program: BackgroundRenderSnapshot<State>.Program) {
            syncBackgroundRunner(stackSize: stackSize, state: state, program: program, invalidatingFrame: invalidatingDemand, invalidatingPresentation: invalidatingPresentation)
        }
        switch scheduling {
        case .mainDisplayLink, .session, .statefulSession, .reflected, .onDemand, .onDemandPasses:
            stopBackgroundRunner()
            switch (invalidatingPresentation, invalidatingDemand) {
            case (true, _): hostState.advanceGeneration()
            case (false, true): hostState.demand.invalidate()
            case (false, false): ()
            }
            (canSubmit ? armMainDisplayLink : stopMainDisplayLink)()
        case .dedicatedThread(let stackSize, let state, let encoder): runBackground(stackSize: stackSize, state: state, program: .direct(encoder))
        case .dedicatedSession(let stackSize, let state, _, let encoder): runBackground(stackSize: stackSize, state: state, program: .session(encoder))
        case .dedicatedPasses(let stackSize, let state, let bundle, _, _, let passes):
            switch prepared?.renderer {
            case let renderer?: runBackground(stackSize: stackSize, state: state, program: .passes(renderer, bundle, passes))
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

    private func armMainDisplayLink() {
        let wantsFrame =
            !scheduling.isBackground && canSubmit && hostState.encoding == nil && recovery == nil && (cadence == .display || hostState.demand.needsFrame)
            && requests.needsFrame(for: configuration.presentation)
        let full = frameRing.map { $0.inFlightCount >= configuration.ringDepth.rawValue } ?? true
        hostState.waitingForCapacity = wantsFrame && full
        let enabled = wantsFrame && !full
        switch (displayLink, metalLayer) {
        case (let link?, _): playback.apply(to: link, enabled: enabled)
        case (nil, let layer?) where enabled:
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            playback.apply(to: link)
            displayLink = link
            link.add(to: .main, forMode: .common)
        default: ()
        }
    }

    private func resolvedBackgroundMode(requestedStackSize: Int) -> MetalSurfaceExecutionPolicy {
        let clampedRequested = max(MetalSurfaceExecutionPolicy.minimumStackSize, requestedStackSize)
        return switch configuration.executionPolicy {
        case .dedicatedThread(let configuredStack): .dedicatedThread(stackSize: max(MetalSurfaceExecutionPolicy.minimumStackSize, max(configuredStack, clampedRequested)))
        case .sharedRunLoop(let maxTicks):
            clampedRequested == MetalSurfaceExecutionPolicy.defaultStackSize ? .sharedRunLoop(maxTicksPerTurn: max(1, maxTicks)) : .dedicatedThread(stackSize: clampedRequested)
        }
    }

    private func syncBackgroundRunner(stackSize: Int, state: State, program: BackgroundRenderSnapshot<State>.Program, invalidatingFrame: Bool, invalidatingPresentation: Bool) {
        let mode = resolvedBackgroundMode(requestedStackSize: stackSize)
        switch background {
        case let active? where active.mode != mode: stopBackgroundRunner()
        default: ()
        }
        let snapshot = BackgroundRenderSnapshot(
            state: state, context: drawableContext, budget: budget, renderActivity: renderActivity, configuration: configuration, visibleExtent: canSubmit ? hostState.drawableSize : nil,
            preparedLibrary: prepared?.library, cadence: cadence, nominalInterval: nominalFrameInterval, program: program, observePresentation: presentationObserver())
        let playback = playback
        switch (background, metalLayer, frameRing) {
        case (let active?, _, _):
            active.delegate.update(snapshot, invalidatingFrame: invalidatingFrame, invalidatingPresentation: invalidatingPresentation)
            active.loop.update(id: active.id, playback: playback)
        case (nil, let layer?, let ring?) where snapshot.isActive:
            do throws(RenderingError) {
                let session = try activeSession(for: ring)
                let id = UUID()
                let loop: DisplayLinkLoop =
                    switch mode {
                    case .sharedRunLoop: .shared
                    case .dedicatedThread(let stack): DisplayLinkLoop(stackSize: stack)
                    }
                let handler = BackgroundRenderDelegate(id: id, snapshot: snapshot, frameRing: ring, session: session, requests: requests, scheduler: loop.scheduler) { [presentationContinuation] in
                    presentationContinuation?.yield(.statusChanged(background: id))
                }
                let wake = loop.register(id: id, layer: layer, delegate: handler, playback: playback) { [weak handler] in handler?.needsDisplayTick() == true }
                handler.setWakeAction(wake)
                wake()
                background = (id, handler, loop, mode)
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
        recovery.take()?.task.cancel()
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
            active.loop.unregister(id: active.id)
        case nil: ()
        }
    }

    // --- [PRESENTATION]

    private func presentationObserver() -> (@Sendable (State?, any CAMetalDrawable, SurfaceAttempt) -> Void)? {
        let layer = presentationGeneration
        switch presentationContinuation {
        case let continuation? where cadence == .demand || onPresentation != nil:
            return { @Sendable state, drawable, attempt in
                drawable.addPresentedHandler { presented in
                    continuation.yield(.presented(layer: layer, timestamp: presented.presentedTime, drawableID: presented.drawableID, state: state, attempt: attempt))
                }
            }
        default: return nil
        }
    }

    private func handlePresentationEvent(_ event: PresentationEvent) {
        switch event {
        case .statusChanged(let id) where background?.id == id: publishStatus()
        case .cleared(let origin) where origin == presentationGeneration && lastPresentation == nil: onPresentation?(nil)
        case .presented(let origin, let timestamp, let drawableID, let state, let attempt) where origin == presentationGeneration:
            let order = (timestamp, drawableID)
            switch timestamp {
            case 0:
                let request = requests.retry(attempt)
                let main = hostState.demand.retry(attempt)
                let worker = background?.delegate.retry(attempt) == true
                switch (request, main, worker) {
                case (false, false, false): ()
                default: syncScheduling()
                }
            case let time where time > 0 && time.isFinite && lastPresentation.map({ $0.order < order }) != false:
                let previous = lastPresentation?.state
                lastPresentation = (order, state)
                switch state {
                case let presented? where presented != previous: onPresentation?(presented)
                default: ()
                }
            default: ()
            }
        default: ()
        }
    }

    // --- [SUBMISSION]

    private func submit(_ job: MainPassJob) throws(RenderingError) {
        switch (job.passes.isEmpty, job.configuration.emptyFrame) {
        case (true, .skip) where hostState.encoding === job.attempt:
            hostState.demand.accept(job.attempt)
            finishAttempt(job.attempt)
        case (true, .skip): ()
        case (true, .clear):
            let ticket = try job.tick.clear(on: job.ring) { [requests] () throws(RenderingError) in try job.attempt.validate(job.tick, for: job.configuration.presentation, requests: requests) }
            finishSubmission(ticket, state: job.state, tick: job.tick, ring: job.ring, session: nil, clock: job.clock, configuration: job.configuration, attempt: job.attempt)
        case (false, _): passContinuation?.yield(job)
        }
    }

    private func executeMainPassJob(_ job: MainPassJob) async {
        do throws(RenderingError) {
            let validate = { @Sendable [requests] () throws(RenderingError) in try job.attempt.validate(job.tick, for: job.configuration.presentation, requests: requests) }
            try validate()
            let ticket = try await job.renderer.submit(
                job.passes, on: job.ring, bundle: job.bundle, drawable: job.tick.drawable, presentation: .manual, label: "Effects.MetalSurface", validate: validate)
            finishSubmission(ticket, state: job.state, tick: job.tick, ring: job.ring, session: nil, clock: job.clock, configuration: job.configuration, attempt: job.attempt)
        } catch { recordSubmissionFailure(error, on: job.ring, attempt: job.attempt) }
    }

    private func finishSubmission(
        _ ticket: GPUSubmission?, state: State?, tick: SurfaceTick, ring: FrameRing, session: ComputeEffectSession?, clock: SurfaceRenderClock, configuration: MetalSurfaceConfiguration,
        attempt: SurfaceAttempt
    ) {
        ticket.map { submission in
            requests.claim(attempt, during: hostState.encoding, tick: tick, for: configuration.presentation).map { accepted in
                self.clock = clock
                hostState.demand.accept(accepted)
                presentationObserver()?(state, tick.drawable, accepted)
                tick.present(transactionally: configuration.presentsWithTransaction)
            }
            completionContinuation?.yield(SurfaceCompletion(ticket: submission, ring: ring, session: session, attempt: attempt, available: tick.gpuTime))
        }
        finishAttempt(attempt)
    }

    private func finishAttempt(_ attempt: SurfaceAttempt) {
        switch hostState.encoding {
        case let active? where active === attempt:
            hostState.encoding = nil
            armMainDisplayLink()
        default: ()
        }
    }

    private func handleCompletion(_ result: Result<GPUCommitMetrics, RenderingError>, job: SurfaceCompletion) {
        switch result {
        case .failure:
            requests.retry(job.attempt)
            hostState.demand.retry(job.attempt)
        case .success: ()
        }
        switch frameRing {
        case let ring? where ring === job.ring && hostState.generation == job.attempt.generation: recordResult(result, on: ring, available: job.available)
        default: ()
        }
        switch frameRing {
        case let ring? where ring === job.ring && (cadence == .demand || hostState.waitingForCapacity): armMainDisplayLink()
        default: ()
        }
    }

    private func recordSubmissionFailure(_ error: RenderingError, on ring: FrameRing, attempt: SurfaceAttempt) {
        switch hostState.encoding {
        case let active? where active === attempt && error.reason != .cancelled:
            hostState.demand.accept(attempt)
            recordResult(.failure(error), on: ring)
        default: ()
        }
        finishAttempt(attempt)
    }

    private func recordResult(_ result: Result<GPUCommitMetrics, RenderingError>, on ring: FrameRing, available: TimeInterval? = nil) {
        switch result {
        case .success(let metrics):
            pipelineError = nil
            circuitBreaker.recordCommitDuration(max(0, metrics.gpuEndTime - metrics.gpuStartTime), available: available)
        case .failure(let error) where error.reason != .cancelled:
            pipelineError = error
            circuitBreaker.recordCommitDuration(circuitBreaker.frameBudgetSeconds.nextUp)
            switch (ring.faultedSubmissionID, recovery, hostState.recoveredGeneration) {
            case (.some, nil, let previous) where previous != hostState.generation:
                let generation = hostState.generation
                let id = UUID()
                hostState.recoveredGeneration = generation
                recovery = (
                    id,
                    Task<Void, Never> { @MainActor [weak self] in
                        let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                        self?.finishRecovery(result, id: id, generation: generation)
                    }
                )
            default: ()
            }
        case .failure: ()
        }
        publishStatus()
    }

    private func finishRecovery(_ result: Result<Void, RenderingError>, id: UUID, generation: UInt64) {
        switch recovery?.id {
        case id?:
            recovery = nil
            switch result {
            case .success:
                pipelineError = nil
                circuitBreaker.reset()
                syncScheduling(invalidatingDemand: true)
            case .failure(let error) where hostState.generation == generation:
                pipelineError = error
                publishStatus()
            case .failure: armMainDisplayLink()
            }
        default: ()
        }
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
