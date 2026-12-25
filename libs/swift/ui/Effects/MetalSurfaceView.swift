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

private struct SurfaceLead: Sendable {
    let order: UInt64
    let frame: SurfaceFrame
}

private struct SurfaceHostState: Sendable {
    var drawableSize: CGSize = .zero
    var drawnSize: CGSize = .zero
    var pixels = PixelContract.edr
    var upscales = false
    var headroom: CGFloat = 1
    var displaySignature: SurfaceDisplaySignature?
}

@MainActor public final class MetalSurfaceView<State: Equatable & Sendable>: NSView {
    private enum Preparation {
        case pending(key: PreparationKey, task: Task<Void, Never>)
        case ready(key: PreparationKey, renderer: Renderer)
        case failed(key: PreparationKey, error: RenderingError)

        var key: PreparationKey {
            switch self {
            case .pending(let key, _), .ready(let key, _), .failed(let key, _): key
            }
        }
    }

    private enum PresentationEvent: Sendable {
        case presented(layer: UInt64, timestamp: CFTimeInterval, drawableID: Int, state: State, attempt: SurfaceAttempt, lead: SurfaceLead?)
        case cleared(layer: UInt64)
        case statusChanged(runner: UUID)
    }

    private var content: MetalSurfaceContent<State>
    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var renderActivity: RenderActivity
    private var pipelines: Set<EffectLibrary.Pipeline>
    private var preparation: Preparation?
    private var frameRing: FrameRing?
    private var windowObservation: WindowObservation?
    private var screenProfileObserver: NotificationCenter.ObservationToken?
    private var runner: (id: UUID, renderer: SurfaceRenderer<State>, loop: DisplayLinkLoop)?
    private var hostState = SurfaceHostState()
    private var progress: (clock: SurfaceRenderClock, pacing: FramePacing)
    private let requests: SurfacePresentationRequests
    private var pipelineError: RenderingError?
    private var lead: SurfaceLead?
    private var leadOrder: (newest: UInt64, shown: UInt64) = (0, 0)
    private var presentationGeneration: UInt64 = 0
    private var retention = SurfaceRetention()
    private var hiddenWait: Task<Void, Never>?
    private var lastPresentation: (order: (CFTimeInterval, Int), state: State)?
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
        self.progress = (SurfaceRenderClock(), FramePacing(limits: configuration.pacing))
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
        let failure: RenderingError? =
            switch preparation {
            case .failed(_, let error): error
            case .pending, .ready, nil: runner.map { active in active.renderer.lastError } ?? pipelineError
            }
        return requests.refusal ?? failure
    }

    public var currentPacing: FramePacing { runner?.renderer.currentPacing ?? progress.pacing }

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

    private var prepared: Renderer? {
        switch (preparation, desiredPreparationKey) {
        case (.ready(let key, let renderer), let desired?) where key == desired: renderer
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

    private var playback: DisplayLinkLoop.Playback {
        let range =
            capabilities?.resolvedFrameRateRange(for: configuration, renderActivity: renderActivity, budget: budget)
            ?? configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        return .init(range: range, latency: configuration.resolvedFrameLatency(for: cadence).rawValue)
    }

    private var nominalFrameInterval: TimeInterval? {
        let range = playback.range
        let rate = Double(range.preferred ?? range.maximum)
        return rate > 0 ? 1 / rate : capabilities?.display.minimumRefreshInterval
    }

    // --- [LIFECYCLE]

    private func startScopedWorkers() {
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
        let isRescheduled = !content.program.isScheduled(like: self.content.program)
        let isReconfigured = isRescheduled || previousConfiguration != configuration || self.budget != budget || self.content.cadence != content.cadence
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
        self.budget = budget
        self.renderActivity = renderActivity
        self.pipelines = pipelines

        progress.pacing = previousConfiguration.pacing == configuration.pacing ? progress.pacing : FramePacing(limits: configuration.pacing)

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
        switch (preparation, pipelineError, runner?.renderer.lastError) {
        case (.failed, _, _), (_, .some, _), (_, _, .some):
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
                _ = activeSession(for: ring)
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
            let toneMapping = configuration.toneMapping.metadata
            let mapsTones = toneMapping != nil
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
                layer.edrMetadata = toneMapping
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
                frameRing = ring
                _ = activeSession(for: ring)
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
        computeSession = nil
        switch (frameRing, layer) {
        case (let ring?, let layer?): ring.residency.detachLayer(layer, from: ring.commandQueue)
        default: ()
        }
        frameRing = nil
    }

    private func activeSession(for ring: FrameRing) -> ComputeEffectSession {
        switch computeSession {
        case let existing? where existing.device === ring.device: return existing
        default:
            let created = ComputeEffectSession(ring: ring)
            created.isResident = canSubmit && cadence == .display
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
                        surface.preparation = .ready(key: key, renderer: prepared)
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
        computeSession?.isResident = canSubmit && cadence == .display
        needsPreparation && prepared == nil ? stopRunner() : syncRunner(invalidatingFrame: invalidatingDemand, invalidatingPresentation: invalidatingPresentation)
        publishStatus()
    }

    private func syncRunner(invalidatingFrame: Bool, invalidatingPresentation: Bool) {
        let snapshot = SurfaceSnapshot(
            content: content, context: drawableContext, budget: budget, renderActivity: renderActivity, configuration: shownConfiguration, visibleExtent: canSubmit ? hostState.drawableSize : nil,
            drawnExtent: hostState.drawnSize, prepared: prepared, nominalInterval: nominalFrameInterval,
            willPresent: { [weak self, lead] isLatest in self?.show(lead, isLatest: isLatest) }, observePresentation: presentationObserver())
        let playback = playback
        switch (runner, metalLayer, frameRing) {
        case (let active?, _, _):
            active.renderer.update(snapshot, invalidatingFrame: invalidatingFrame, invalidatingPresentation: invalidatingPresentation)
            active.loop.update(id: active.id, playback: playback)
        case (nil, let layer?, let ring?) where snapshot.isActive:
            let id = UUID()
            let loop = content.program.execution?.displayLinkLoop() ?? DisplayLinkLoop.interface
            let renderer = SurfaceRenderer(
                id: id, snapshot: snapshot, ring: ring, session: activeSession(for: ring), requests: requests, scheduler: loop.scheduler, resuming: progress,
                statusChanged: { [presentationContinuation] in _ = presentationContinuation?.yield(.statusChanged(runner: id)) })
            let isEligible: @Sendable () -> Bool = { [weak renderer] in renderer?.needsDisplayTick() ?? false }
            let wake = loop.register(id: id, layer: layer, delegate: renderer, playback: playback, isEligible: isEligible)
            renderer.setWakeAction(wake)
            wake()
            runner = (id, renderer, loop)
        default: ()
        }
    }

    private func stopScheduling() {
        stopRunner()
        computeSession?.isResident = false
    }

    private func stopRunner() {
        switch runner.take() {
        case let active?:
            progress = active.renderer.stop()
            active.loop.unregister(id: active.id)
        case nil: ()
        }
    }

    // --- [FRAMES]

    func follow(_ frame: SurfaceFrame?) {
        switch (lead?.frame, frame) {
        case (nil, let first?): first.leads(true)
        case (let last?, nil): last.leads(false)
        case (.some, .some), (nil, nil): ()
        }
        leadOrder.newest &+= 1
        lead = frame.map { frame in SurfaceLead(order: leadOrder.newest, frame: frame) }
    }

    private func show(_ drawn: SurfaceLead?, isLatest: Bool) {
        switch isLatest ? lead : drawn {
        case let next? where lead != nil && next.order > leadOrder.shown:
            leadOrder.shown = next.order
            next.frame.present()
        case .some, nil: ()
        }
    }

    private func replaceLostRing() { (frameRing?.needsReplacement == true ? rebuildFrameRingIfMounted : nil)?() }

    // --- [PRESENTATION]

    private func presentationObserver() -> (@Sendable (State, any CAMetalDrawable, SurfaceAttempt) -> Void)? {
        let layer = presentationGeneration
        switch presentationContinuation {
        case let continuation? where cadence != .display || onPresentation != nil || lead != nil:
            return { @Sendable [lead] state, drawable, attempt in
                drawable.addPresentedHandler { presented in
                    continuation.yield(.presented(layer: layer, timestamp: presented.presentedTime, drawableID: presented.drawableID, state: state, attempt: attempt, lead: lead))
                }
            }
        default: return nil
        }
    }

    private func handlePresentationEvent(_ event: PresentationEvent) {
        switch event {
        case .statusChanged(let id) where runner?.id == id:
            (runner?.renderer.isRecovering == true ? nil : replaceLostRing)?()
            publishStatus()
        case .cleared(let origin) where origin == presentationGeneration && lastPresentation == nil: onPresentation?(nil)
        case .presented(let origin, let timestamp, let drawableID, let state, let attempt, let drawn) where origin == presentationGeneration:
            let order = (timestamp, drawableID)
            switch timestamp {
            case 0:
                let request = requests.retry(attempt)
                let demand = runner?.renderer.retry(attempt) == true
                request || demand ? syncScheduling() : show(nil, isLatest: runner?.renderer.isLatest(attempt) == true)
            case let time where time > 0 && time.isFinite && lastPresentation.map({ $0.order < order }) != false:
                let previous = lastPresentation?.state
                lastPresentation = (order, state)
                show(drawn, isLatest: runner?.renderer.isLatest(attempt) == true)
                (state == previous ? nil : onPresentation)?(state)
            default: ()
            }
        default: ()
        }
    }

    // --- [STATUS]

    private func publishStatus() {
        let isRecovering = runner?.renderer.isRecovering == true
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
        show(nil, isLatest: lastPipelineError != nil || runner?.renderer.awaitsFrame != true)
    }

    func emitCurrentStatus() { statusContinuation?.yield(status) }
}
