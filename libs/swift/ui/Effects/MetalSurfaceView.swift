public import AppKit
internal import Concurrency
public import Foundation
internal import Host
public import Interface
@unsafe @preconcurrency internal import Metal
internal import MetalFX
@unsafe @preconcurrency public import QuartzCore
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

private struct SurfaceDisplaySignature: Equatable, Sendable {
    let deviceID: UInt64
    let pixelFormat: MTLPixelFormat
    let colorSpace: PixelColorSpace
    let dynamicRange: SurfaceDynamicRange
    let headroom: CGFloat
    let drawableAccess: MetalSurfaceConfiguration.DrawableAccess
    let presentsWithTransaction: Bool
    let ringDepth: RingDepth
    let contentsGravity: CALayerContentsGravity
    let isOpaque: Bool
    let toneMapping: MetalSurfaceConfiguration.ToneMapping
}

private struct PreparationKey: Equatable, Sendable {
    let deviceID: UInt64
    let pixelFormat: MTLPixelFormat
    let pipelines: Set<EffectLibrary.Pipeline>
}

private struct SurfaceHostState: Sendable {
    var generation: UInt64 = 0
    var drawableSize: CGSize = .zero
    var drawnSize: CGSize = .zero
    var pixels = PixelContract.edr
    var upscales = false
    var headroom: CGFloat = 1
    var displaySignature: SurfaceDisplaySignature?
    var demand = SurfaceDemand()
    var encoding: SurfaceAttempt?
    var waitingForCapacity = false

    mutating func advanceGeneration() {
        generation &+= 1
        encoding.take()?.invalidate()
        waitingForCapacity = false
        demand.invalidate()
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

    private struct MainPassJob: Sendable {
        let passes: [Pass]
        let renderer: Renderer
        let content: MetalSurfaceContent<State>
        let tick: SurfaceTick
        let ring: FrameRing
        let clock: SurfaceRenderClock
        let configuration: MetalSurfaceConfiguration
        let attempt: SurfaceAttempt
    }

    private enum PresentationEvent: Sendable {
        case presented(layer: UInt64, timestamp: CFTimeInterval, drawableID: Int, state: State, attempt: SurfaceAttempt)
        case cleared(layer: UInt64)
        case statusChanged(background: UUID)
    }

    private var content: MetalSurfaceContent<State>
    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var renderActivity: RenderActivity
    private var pipelines: Set<EffectLibrary.Pipeline>
    private var preparation: Preparation?
    private var frameRing: FrameRing?
    private var displayLink: CAMetalDisplayLink?
    private var windowObservation: WindowObservation?
    private var screenProfileObserver: NotificationCenter.ObservationToken?
    private var background: (id: UUID, delegate: BackgroundRenderDelegate<State>, loop: DisplayLinkLoop)?
    private var hostState = SurfaceHostState()
    private var clock = SurfaceRenderClock()
    private let requests: SurfacePresentationRequests
    private var recovery: (id: UUID, task: Task<Void, Never>)?
    private var pacing: FramePacing
    private var pipelineError: RenderingError?
    private var presentationGeneration: UInt64 = 0
    private var retention = SurfaceRetention()
    private var hiddenWait: Task<Void, Never>?
    private var lastPresentation: (order: (CFTimeInterval, Int), state: State)?
    private var completionContinuation: AsyncStream<SurfaceCompletion>.Continuation?
    private var completionDrainTask: Task<Void, Never>?
    private var passContinuation: AsyncStream<MainPassJob>.Continuation?
    private var passWorkerTask: Task<Void, Never>?
    private var presentationContinuation: AsyncStream<PresentationEvent>.Continuation?
    private var presentationTask: Task<Void, Never>?
    private var statusContinuation: AsyncStream<MetalSurfaceStatus>.Continuation?
    private var statusTask: Task<Void, Never>?
    var isInView = true
    var onPresentation: (@MainActor @Sendable (State?) -> Void)?
    var onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?
    public private(set) var metalLayer: CAMetalLayer?
    public private(set) var computeSession: ComputeEffectSession?
    public private(set) var capabilities: SurfaceCapabilities?
    public private(set) var status: MetalSurfaceStatus = .idle

    public init(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), context: EffectContext = .idle, budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active, pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        self.content = content
        self.configuration = configuration
        self.context = context
        self.budget = budget
        self.renderActivity = renderActivity
        self.pipelines = pipelines
        self.requests = SurfacePresentationRequests(content.cadence)
        self.pacing = FramePacing(limits: configuration.pacing)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        startScopedWorkers()
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        onPresentation = nil
        onStatusChange = nil
        tearDown()
    }

    public var lastPipelineError: RenderingError? {
        switch (requests.refusal, background, preparation) {
        case (let refusal?, _, _): refusal
        case (nil, let active?, _): active.delegate.lastError
        case (nil, nil, .failed(_, let error)): error
        case (nil, nil, _): pipelineError
        }
    }

    public var currentPacing: FramePacing { background?.delegate.currentPacing ?? pacing }

    private var isAttachedToWindow: Bool { !isHiddenOrHasHiddenAncestor && (unsafe window != nil) }

    private var isShown: Bool { isInView && isAttachedToWindow && (unsafe window?.occlusionState.contains(.visible) == true) && (unsafe window?.isMiniaturized == false) }

    private var hasDrawableSize: Bool { hostState.drawableSize.width > 0 && hostState.drawableSize.height > 0 }

    private var canSubmit: Bool { isShown && hasDrawableSize && !renderActivity.isPaused && budget.permitsShaders && (!needsPreparation || prepared != nil) }

    private var needsPreparation: Bool { content.program.form == .passes || !pipelines.isEmpty }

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
        let width = hostState.drawnSize.width
        return context.withTime(context.time, pixelLength: width > 0 ? bounds.width / width : nil, headroom: Float(headroom))
    }

    private var shownConfiguration: MetalSurfaceConfiguration { configuration.with { shown in shown.pixels = hostState.pixels } }

    private var headroom: CGFloat {
        switch hostState.displaySignature?.dynamicRange {
        case .standard: 1
        default: unsafe window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
        }
    }

    private var cadence: EffectPass.Cadence { content.cadence.resolved(in: budget) }

    private var desiredResidencyPolicy: ComputeEffectSession.ResidencyPolicy { cadence.residencyPolicy(isActive: canSubmit) }

    private var playback: DisplayLinkLoop.Playback {
        let range =
            capabilities?.resolvedFrameRateRange(for: configuration, renderActivity: renderActivity, budget: budget)
            ?? configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        return .init(range: range, latency: configuration.resolvedFrameLatency(for: cadence).rawValue)
    }

    private var framesInFlight: Int { cadence == .display ? pacing.framesInFlight(of: configuration.ringDepth.rawValue) : configuration.ringDepth.rawValue }

    private var nominalFrameInterval: TimeInterval? {
        let range = playback.range
        let rate = Double(range.preferred ?? range.maximum)
        return rate > 0 ? 1 / rate : capabilities?.display.minimumRefreshInterval
    }

    // --- [LIFECYCLE]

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

    public func update(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity,
        pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        let previousConfiguration = self.configuration
        let isReconfigured = previousConfiguration != configuration || self.budget != budget || self.content.cadence != content.cadence
        let isRescheduled = !content.program.isScheduled(like: self.content.program)
        let isPresentationStale = isRescheduled || self.pipelines != pipelines || self.content.cadence != content.cadence
        let isContextStale = self.context.contentIdentity != context.contentIdentity || self.context.interaction != context.interaction
        let isPolicyStale = self.budget != budget || self.renderActivity != renderActivity || previousConfiguration.emptyFrame != configuration.emptyFrame
        let invalidatesDemand = content.redraws(after: self.content) || isContextStale || isPolicyStale

        let isProgramReplaced = isRescheduled || self.pipelines != pipelines
        let isValueChanged = self.content.state != content.state || self.content.invalidation != content.invalidation
        self.content = content
        self.configuration = configuration
        requests.update(content.cadence)
        requests.recordFaults { faults in
            switch (isProgramReplaced, isValueChanged) {
            case (true, _): faults.replaceProgram()
            case (false, true): faults.changeValue()
            case (false, false): ()
            }
        }
        self.context = context
        clock = budget.isPaused ? clock.paused : clock
        self.budget = budget
        self.renderActivity = renderActivity
        self.pipelines = pipelines

        pacing = previousConfiguration.pacing == configuration.pacing ? pacing : FramePacing(limits: configuration.pacing)

        let signatureChanged = isReconfigured && configureLayer()
        switch (previousConfiguration.ringDepth == configuration.ringDepth, isRescheduled) {
        case (false, _): rebuildFrameRingIfMounted()
        case (true, true): stopScheduling()
        case (true, false): ()
        }
        syncScheduling(invalidatingDemand: invalidatesDemand, invalidatingPresentation: signatureChanged || isPresentationStale)
    }

    public func requestRedraw() {
        requests.recordFaults { faults in faults.replaceProgram() }
        switch (content.program.execution, preparation, pipelineError) {
        case (nil, .failed, _), (nil, _, .some):
            pipelineError = nil
            resetPreparation()
            syncScheduling(invalidatingDemand: true, invalidatingPresentation: true)
        default: syncScheduling(invalidatingDemand: true)
        }
    }

    public func tearDown() {
        windowObservation = nil
        screenProfileObserver = nil
        releaseDrawableLayer()
        stopScopedWorkers()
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

    // --- [VIEW_EVENTS]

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
        syncScheduling()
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

    // --- [DRAWABLE]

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
        let brightness = headroom
        let brightened = hostState.headroom != brightness
        hostState.headroom = brightness
        reconcilePreparation()
        syncScheduling(invalidatingDemand: brightened, invalidatingPresentation: invalidatingDemand || signatureChanged)
    }

    private func mountDrawableLayer() {
        let drawableLayer = CAMetalLayer()
        metalLayer = drawableLayer
        _ = configureLayer()
        switch drawableLayer.device {
        case let device?:
            do throws(RenderingError) {
                let ring =
                    switch frameRing {
                    case let kept? where kept.device === device: kept
                    default: try FrameRing(device: device, depth: configuration.ringDepth, label: configuration.label)
                    }
                try ring.residency.attachLayer(drawableLayer, to: ring.commandQueue, owner: self, evictable: false)
                _ = try activeSession(for: ring)
                layer?.addSublayer(drawableLayer)
                frameRing = ring
                pipelineError = nil
            } catch { pipelineError = error }
        case nil: pipelineError = .metal4Unsupported
        }
        publishStatus()
    }

    @discardableResult private func configureLayer() -> Bool {
        switch metalLayer {
        case let layer?:
            let device = layer.device ?? layer.preferredDevice ?? MTLCreateSystemDefaultDevice()
            layer.device = device
            layer.name = configuration.label
            let resolvedCapabilities = device.map { SurfaceCapabilities(device: $0, screen: unsafe window?.screen) }
            capabilities = resolvedCapabilities
            let mapsTones = configuration.toneMapping != .none
            let effectivePixels = resolvedCapabilities?.resolvedPixels(for: configuration.pixels, isOpaque: configuration.isOpaque && !mapsTones) ?? configuration.pixels
            let upscales = configuration.upscaling == .spatial && content.program.form == .passes && device.map(MTLFXSpatialScalerDescriptor.supportsMetal4FX) == true
            let access = upscales ? .shaderReadWrite : configuration.drawableAccess
            hostState.pixels = effectivePixels
            hostState.upscales = upscales
            let isFocused = unsafe window?.isKeyWindow ?? true
            let dynamicRange =
                resolvedCapabilities?.preferredDynamicRange(for: configuration.pixels, preference: configuration.dynamicRangePreference, budget: budget, isFocused: isFocused)
                ?? (configuration.pixels.dynamicRange.isExtended ? .high : .standard)
            let headroom = resolvedCapabilities?.resolvedHeadroom(for: configuration.pixels, dynamicRange: dynamicRange) ?? CGFloat(effectivePixels.dynamicRange.effectiveHeadroom)
            let nextSignature = device.map { resolvedDevice in
                SurfaceDisplaySignature(
                    deviceID: resolvedDevice.registryID, pixelFormat: effectivePixels.drawablePixelFormat, colorSpace: effectivePixels.drawableColorSpace, dynamicRange: dynamicRange,
                    headroom: headroom, drawableAccess: access, presentsWithTransaction: configuration.presentsWithTransaction, ringDepth: configuration.ringDepth,
                    contentsGravity: configuration.contentsGravity, isOpaque: configuration.isOpaque, toneMapping: configuration.toneMapping)
            }
            let changed = hostState.displaySignature != nextSignature
            (changed ? layer : nil).map { layer in
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.pixelFormat = effectivePixels.drawablePixelFormat
                layer.colorspace = effectivePixels.drawableColorSpace.cgColorSpace
                layer.wantsExtendedDynamicRangeContent = mapsTones || dynamicRange != .standard
                layer.edrMetadata = configuration.toneMapping.metadata
                layer.preferredDynamicRange = dynamicRange.layerDynamicRange
                layer.contentsHeadroom = mapsTones ? 0 : headroom
                layer.toneMapMode = mapsTones || dynamicRange == .standard ? .automatic : .ifSupported
                layer.presentsWithTransaction = configuration.presentsWithTransaction
                layer.framebufferOnly = access == .renderAttachment
                layer.maximumDrawableCount = configuration.ringDepth.rawValue
                layer.contentsGravity = configuration.contentsGravity
                layer.isOpaque = configuration.isOpaque
                CATransaction.commit()
                hostState.displaySignature = nextSignature
            }
            let resized = updateDrawableSize()
            return changed || resized
        case nil: return false
        }
    }

    @discardableResult private func updateDrawableSize(onResize: () -> Void = {}) -> Bool {
        let scale = unsafe window?.backingScaleFactor ?? 1.0
        let bounds = bounds
        let whole = CGSize(width: (bounds.width * scale).rounded(.up), height: (bounds.height * scale).rounded(.up))
        let resolution = configuration.resolution(for: cadence, budget: budget)
        let drawn = CGSize(width: (whole.width * resolution).rounded(.up), height: (whole.height * resolution).rounded(.up))
        let pixels = hostState.upscales ? whole : drawn
        switch (metalLayer, scale, pixels.width, pixels.height) {
        case (let layer?, CGFloat.leastNonzeroMagnitude...CGFloat.greatestFiniteMagnitude, 0...CGFloat.greatestFiniteMagnitude, 0...CGFloat.greatestFiniteMagnitude)
        where layer.frame != bounds || layer.contentsScale != scale || (hostState.drawableSize, hostState.drawnSize) != (pixels, drawn):
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = bounds
            layer.contentsScale = scale
            layer.drawableSize = pixels
            CATransaction.commit()
            (hostState.drawableSize, hostState.drawnSize) = (pixels, drawn)
            requests.recordFaults { faults in faults.changeValue() }
            onResize()
            return true
        default: return false
        }
    }

    private func rebuildFrameRingIfMounted() {
        switch (metalLayer, metalLayer?.device) {
        case (let layer?, let device?):
            stopScheduling()
            detachRingResources(layer: layer)
            do throws(RenderingError) {
                let ring = try FrameRing(device: device, depth: configuration.ringDepth, label: configuration.label)
                try ring.residency.attachLayer(layer, to: ring.commandQueue, owner: self, evictable: false)
                let session = try ComputeEffectSession(ring: ring, residencyPolicy: desiredResidencyPolicy, label: "\(configuration.label).Session")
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
        default: detachRingResources(layer: nil)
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

    private func activeSession(for ring: FrameRing) throws(RenderingError) -> ComputeEffectSession {
        switch computeSession {
        case let existing? where existing.device === ring.device: return existing
        default:
            let created = try ComputeEffectSession(ring: ring, residencyPolicy: desiredResidencyPolicy, label: "\(configuration.label).Session")
            computeSession = created
            return created
        }
    }

    private func perform(_ step: SurfaceRetention.Step) {
        switch step {
        case .mount: mountDrawableLayer()
        case .cancelWait: hiddenWait.take()?.cancel()
        case .releaseDrawables: releaseDrawables()
        case .release: releaseDrawableLayer()
        case .wait(let rest, let id):
            hiddenWait = Task { [weak self] in
                let shortage = { @Sendable () async -> MemoryPressure? in await MemoryPressure.levels().first { level in level >= .warning } }
                switch await Task.withDeadline(in: rest, shortage) {
                case .some: ()
                case nil:
                    self?.endWait(id, isMemoryShort: false)
                    _ = await shortage()
                }
                self?.endWait(id, isMemoryShort: true)
            }
        }
    }

    private func endWait(_ id: Int, isMemoryShort: Bool) { retention.endWait(id, isMemoryShort: isMemoryShort).forEach(perform) }

    private func releaseDrawableLayer() {
        hiddenWait.take()?.cancel()
        retention.clear()
        releaseDrawables()
        resetPreparation()
        detachRingResources(layer: nil)
        publishStatus()
    }

    private func releaseDrawables() {
        stopScheduling()
        switch (frameRing, metalLayer) {
        case (let ring?, let layer?): ring.residency.detachLayer(layer, from: ring.commandQueue)
        default: ()
        }
        metalLayer.take()?.removeFromSuperlayer()
        (hostState.drawableSize, hostState.drawnSize) = (.zero, .zero)
        hostState.displaySignature = nil
        requests.reset()
        presentationGeneration &+= 1
        switch lastPresentation.take() {
        case .some: presentationContinuation?.yield(.cleared(layer: presentationGeneration))
        case nil: ()
        }
        publishStatus()
    }

    // --- [PREPARATION]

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

    // --- [SCHEDULING]

    private func syncScheduling(invalidatingDemand: Bool = false, invalidatingPresentation: Bool = false) {
        retention.update(isShown: isShown, permitsShaders: budget.permitsShaders, hiddenRetention: configuration.hiddenRetention).forEach(perform)
        (isShown ? nil : requests)?.hide()
        switch (preparation, invalidatingDemand || invalidatingPresentation) {
        case (.failed, true): resetPreparation()
        default: ()
        }
        reconcilePreparation()
        startPreparation()
        computeSession?.setResidencyPolicy(desiredResidencyPolicy)
        switch content.program {
        case .main:
            stopBackgroundRunner()
            switch (invalidatingPresentation, invalidatingDemand) {
            case (true, _): hostState.advanceGeneration()
            case (false, true): hostState.demand.invalidate()
            case (false, false): ()
            }
            (canSubmit ? armMainDisplayLink : stopMainDisplayLink)()
        case .background(.passes, _) where prepared == nil: stopBackgroundRunner()
        case .background(let program, let execution):
            syncBackgroundRunner(program: program, execution: execution, invalidatingFrame: invalidatingDemand, invalidatingPresentation: invalidatingPresentation)
        }
        publishStatus()
    }

    private func armMainDisplayLink() {
        let wantsFrame =
            content.program.execution == nil && canSubmit && hostState.encoding == nil && recovery == nil && (cadence == .display || hostState.demand.needsFrame)
            && requests.needsFrame(for: content.cadence)
        let full = frameRing.map { $0.inFlightCount >= framesInFlight } ?? true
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

    private func syncBackgroundRunner(program: MetalSurfaceProgram<State>.Background, execution: MetalSurfaceExecutionPolicy, invalidatingFrame: Bool, invalidatingPresentation: Bool) {
        let snapshot = BackgroundRenderSnapshot(
            state: content.state, cadence: content.cadence, program: program, execution: execution, context: drawableContext, budget: budget, renderActivity: renderActivity,
            configuration: shownConfiguration, visibleExtent: canSubmit ? hostState.drawableSize : nil, drawnExtent: hostState.drawnSize, pixels: hostState.pixels, prepared: prepared,
            nominalInterval: nominalFrameInterval, observePresentation: presentationObserver())
        let playback = playback
        switch (background, metalLayer, frameRing) {
        case (let active?, _, _):
            active.delegate.update(snapshot, invalidatingFrame: invalidatingFrame, invalidatingPresentation: invalidatingPresentation)
            active.loop.update(id: active.id, playback: playback)
        case (nil, let layer?, let ring?) where snapshot.isActive:
            do throws(RenderingError) {
                let session = try activeSession(for: ring)
                let id = UUID()
                let loop = execution.displayLinkLoop()
                let handler = BackgroundRenderDelegate(id: id, snapshot: snapshot, frameRing: ring, session: session, requests: requests, scheduler: loop.scheduler) { [presentationContinuation] in
                    presentationContinuation?.yield(.statusChanged(background: id))
                }
                let wake = loop.register(id: id, layer: layer, delegate: handler, playback: playback) { [weak handler] in handler?.needsDisplayTick() == true }
                handler.setWakeAction(wake)
                wake()
                background = (id, handler, loop)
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

    // --- [SUBMISSION]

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

    private func processDisplayTick(_ tick: SurfaceTick) {
        let cadence = cadence
        nominalFrameInterval.map { interval in pacing.target(interval) }
        switch frameRing {
        case let ring? where canSubmit && recovery == nil && hostState.encoding == nil && tick.extent == hostState.drawableSize && requests.needsFrame(for: content.cadence):
            switch ring.inFlightCount {
            case framesInFlight...:
                hostState.waitingForCapacity = true
                displayLink?.isPaused = true
            case _
            where clock.admits(presentation: tick.presentation, configuration: configuration, pacing: cadence == .display ? pacing : nil) && (cadence == .display || hostState.demand.needsFrame):
                let attempt = SurfaceAttempt(generation: hostState.generation, revision: hostState.demand.revision, content: requests.content, begun: CACurrentMediaTime())
                let (content, configuration) = (content, shownConfiguration)
                hostState.encoding = attempt
                hostState.waitingForCapacity = false
                displayLink?.isPaused = cadence != .display
                let (nextClock, context) = clock.advancing(to: tick, context: drawableContext, configuration: configuration, budget: budget, nominalInterval: nominalFrameInterval)
                do throws(RenderingError) {
                    @MainActor func submitFrame(session: ComputeEffectSession? = nil, encode: (inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
                        let validate = { [requests] () throws(RenderingError) in try attempt.validate(for: content.cadence, requests: requests) }
                        let ticket = try tick.submit(
                            on: ring, library: prepared?.library, label: configuration.label, validate: validate,
                            encode: { graph throws(RenderingError) in
                                try session?.useResidency(in: graph)
                                try encode(&graph)
                            })
                        finishSubmission(ticket, content: content, tick: tick, ring: ring, session: session, clock: nextClock, configuration: configuration, attempt: attempt)
                    }
                    switch (content.program, prepared?.renderer) {
                    case (.main(.encoder(let encode)), _):
                        try submitFrame { graph throws(RenderingError) in try encode(&graph, tick.drawable, tick.extent, tick.presentation, content.state, context, budget) }
                    case (.main(.session(let encode)), _):
                        let session = try activeSession(for: ring)
                        try submitFrame(session: session) { graph throws(RenderingError) in try encode(&graph, tick.drawable, tick.extent, tick.presentation, content.state, context, budget, session) }
                    case (.main(.passes(_, let make)), let renderer?):
                        let target = try tick.frame(at: context.time, drawing: hostState.drawnSize, by: renderer, on: ring, upscaling: hostState.pixels.upscaling)
                        let passes = try make(target.frame, content.state, context, budget)
                        try submit(
                            MainPassJob(
                                passes: passes.isEmpty ? [] : passes + target.finish, renderer: renderer, content: content, tick: tick, ring: ring, clock: nextClock, configuration: configuration,
                                attempt: attempt))
                    case (.main(.passes), nil), (.background, _): finishAttempt(attempt)
                    }
                } catch { recordSubmissionFailure(error, on: ring, attempt: attempt) }
            default: ()
            }
        default: ()
        }
    }

    private func submit(_ job: MainPassJob) throws(RenderingError) {
        switch (job.passes.isEmpty, job.configuration.emptyFrame) {
        case (true, .skip) where hostState.encoding === job.attempt:
            hostState.demand.accept(job.attempt)
            finishAttempt(job.attempt)
        case (true, .skip): ()
        case (true, .clear):
            let ticket = try job.tick.clear(on: job.ring) { [requests] () throws(RenderingError) in try job.attempt.validate(for: job.content.cadence, requests: requests) }
            finishSubmission(ticket, content: job.content, tick: job.tick, ring: job.ring, session: nil, clock: job.clock, configuration: job.configuration, attempt: job.attempt)
        case (false, _): passContinuation?.yield(job)
        }
    }

    private func executeMainPassJob(_ job: MainPassJob) async {
        do throws(RenderingError) {
            let validate = { @Sendable [requests] () throws(RenderingError) in try job.attempt.validate(for: job.content.cadence, requests: requests) }
            try validate()
            let ticket = try await job.renderer.submit(
                job.passes, on: job.ring, bundle: job.content.program.bundle, drawable: job.tick.drawable, presentation: .manual, label: job.configuration.label, validate: validate)
            finishSubmission(ticket, content: job.content, tick: job.tick, ring: job.ring, session: nil, clock: job.clock, configuration: job.configuration, attempt: job.attempt)
        } catch { recordSubmissionFailure(error, on: job.ring, attempt: job.attempt) }
    }

    private func finishSubmission(
        _ ticket: GPUSubmission?, content: MetalSurfaceContent<State>, tick: SurfaceTick, ring: FrameRing, session: ComputeEffectSession?, clock: SurfaceRenderClock,
        configuration: MetalSurfaceConfiguration, attempt: SurfaceAttempt
    ) {
        ticket.map { submission in
            requests.claim(attempt, during: hostState.encoding, for: content.cadence).map { accepted in
                self.clock = clock
                hostState.demand.accept(accepted)
                presentationObserver()?(content.state, tick.drawable, accepted)
                tick.present(transactionally: configuration.presentsWithTransaction)
            }
            completionContinuation?.yield(SurfaceCompletion(ticket: submission, ring: ring, session: session, attempt: attempt, encoded: CACurrentMediaTime() - attempt.begun))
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

    // --- [COMPLETION]

    private func handleCompletion(_ result: Result<GPUCommitMetrics, RenderingError>, job: SurfaceCompletion) {
        switch result {
        case .failure(let error):
            requests.retry(job.attempt)
            requests.recordFaults { faults in faults.fail(error, of: job.attempt.content) }
            hostState.demand.retry(job.attempt)
        case .success: requests.recordFaults { faults in faults.complete() }
        }
        switch frameRing {
        case let ring? where ring === job.ring && hostState.generation == job.attempt.generation: recordResult(result, on: ring, encoded: job.encoded)
        default: ()
        }
        switch frameRing {
        case let ring? where ring === job.ring && (cadence != .display || hostState.waitingForCapacity): armMainDisplayLink()
        default: ()
        }
    }

    private func recordSubmissionFailure(_ error: RenderingError, on ring: FrameRing, attempt: SurfaceAttempt) {
        switch hostState.encoding {
        case let active? where active === attempt && error != .cancelled:
            hostState.demand.accept(attempt)
            recordResult(.failure(error), on: ring)
        default: ()
        }
        finishAttempt(attempt)
    }

    private func recordResult(_ result: Result<GPUCommitMetrics, RenderingError>, on ring: FrameRing, encoded: TimeInterval = 0) {
        switch result {
        case .success(let metrics):
            pipelineError = nil
            pacing.record(max(metrics.gpuEndTime - metrics.gpuStartTime, encoded), at: CACurrentMediaTime())
        case .failure(let error) where error != .cancelled:
            pipelineError = error
            pacing.rest(at: CACurrentMediaTime())
            switch (ring.faultedSubmissionID, recovery) {
            case (.some, nil):
                let id = UUID()
                requests.recordFaults { faults in faults.recover(from: error) }
                recovery = (
                    id,
                    Task<Void, Never> { @MainActor [weak self] in
                        let result = await Result { () async throws(RenderingError) in try await ring.recoverFromFault() }
                        self?.finishRecovery(result, id: id)
                    }
                )
            default: ()
            }
        case .failure: ()
        }
        publishStatus()
    }

    private func finishRecovery(_ result: Result<Void, RenderingError>, id: UUID) {
        switch recovery?.id {
        case id?:
            recovery = nil
            switch result {
            case .success:
                pipelineError = nil
                syncScheduling(invalidatingDemand: true)
            case .failure(let error):
                requests.recordFaults { faults in faults.refuse(error) }
                replaceLostRing()
                publishStatus()
            }
        default: ()
        }
    }

    private func replaceLostRing() { (frameRing?.needsReplacement == true ? rebuildFrameRingIfMounted : nil)?() }

    // --- [PRESENTATION]

    private func presentationObserver() -> (@Sendable (State, any CAMetalDrawable, SurfaceAttempt) -> Void)? {
        let layer = presentationGeneration
        switch presentationContinuation {
        case let continuation? where cadence != .display || onPresentation != nil:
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
        case .statusChanged(let id) where background?.id == id:
            (background?.delegate.isRecovering == true ? nil : replaceLostRing)?()
            publishStatus()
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
                (state == previous ? nil : onPresentation)?(state)
            default: ()
            }
        default: ()
        }
    }

    // --- [STATUS]

    private func publishStatus() {
        let isRecovering = recovery != nil || background?.delegate.isRecovering == true
        let current: MetalSurfaceStatus =
            switch (frameRing, lastPipelineError, preparation, canSubmit, capabilities) {
            case (nil, let error?, _, _, _): .unavailable(error)
            case (_, let error?, _, _, _): .faulted(error)
            case (_, nil, .pending, _, _): .preparing
            case (.some, nil, _, true, let resolved?): .active(resolved)
            case (.some, nil, _, false, _): .paused
            default: .idle
            }
        let next = isRecovering ? status : current
        switch status {
        case next: ()
        default:
            status = next
            statusContinuation?.yield(next)
        }
    }

    func emitCurrentStatus() { statusContinuation?.yield(status) }
}
