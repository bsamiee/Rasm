public import AppKit
internal import Concurrency
internal import Containers
internal import Encoding
public import Foundation
internal import Host
internal import Imaging
public import Interface
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import QuartzCore
internal import ReconstructionLayout
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public final class MetalSurfaceView<State: Equatable & Sendable>: NSView {
    private var content: MetalSurfaceContent<State>
    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var renderActivity: RenderActivity
    private var pipelines: Set<EffectLibrary.Pipeline>
    private var shown: MetalSurfaceConfiguration
    private var drawableSize = CGSize.zero
    private var drawnSize = CGSize.zero
    private var ring: Result<FrameRing, RenderingError>?
    private let preparation = SurfacePreparation()
    private var retention = SurfaceRetention.empty
    private var rest: Task<Void, Never>?
    private var windowObservation: WindowObservation?
    private var layerCount: UInt64 = 0
    private var lastPresented: (moment: CFTimeInterval, drawable: Int)?
    private var shownObserver: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    private let events: AsyncStream<SurfaceEvent<State>>.Continuation
    private let renderer: SurfaceRenderer<State>
    private var lead: SurfaceLead?
    var isInView = true
    var clock: EffectClock?
    var onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    var onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?
    public private(set) var metalLayer: CAMetalLayer?
    public private(set) var computeSession: ComputeEffectSession?
    public private(set) var capabilities: SurfaceCapabilities?
    public private(set) var status: MetalSurfaceStatus = .idle

    public init(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), context: EffectContext = .idle, budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active, pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        let (stream, events) = AsyncStream.makeStream(of: SurfaceEvent<State>.self)
        (self.content, self.configuration, self.context) = (content, configuration, context)
        (self.budget, self.renderActivity, self.pipelines) = (budget, renderActivity, pipelines)
        (self.shown, self.events) = (configuration, events)
        renderer = SurfaceRenderer(
            SurfaceSnapshot(
                content: content, configuration: configuration, context: context, budget: budget, activity: renderActivity, clock: nil, lead: nil,
                playback: SurfaceLink.Playback(range: configuration.preferredFrameRateRange, latency: 1), interval: nil, extent: nil, referencePeak: nil, size: .zero, drawn: .zero, layer: 0,
                isObserved: false), reportingTo: events)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        events.yield(.status(status))
        Task<Void, Never> { @MainActor [weak self] in await stream.forEach { event in self?.receive(event) } }
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        onStatusChange = nil
        tearDown()
        events.finish()
    }

    public var lastPipelineError: RenderingError? { preparation.failure ?? ring?.failure ?? renderer.error }

    public var currentPacing: FramePacing { renderer.pacing }

    private var isShown: Bool {
        let isAttached: Bool = isInView && !isHiddenOrHasHiddenAncestor
        return unsafe isAttached && window?.occlusionState.contains(.visible) == true && window?.isMiniaturized == false
    }

    private var isPrepared: Bool { pipelines.isEmpty || preparation.isReady }

    private var canSubmit: Bool {
        let hasSize: Bool = drawableSize.width > 0 && drawableSize.height > 0
        return isShown && hasSize && !renderActivity.isPaused && budget.permitsShaders && isPrepared && ring?.success != nil
    }

    // --- [CHANGES]

    public func update(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity,
        pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        let change = content.change(after: self.content)
        let (isMoved, isRescheduled) = (content.device !== self.content.device, content.program.execution != self.content.program.execution)
        let isRebuilt: Bool = isMoved || configuration.ringDepth != self.configuration.ringDepth
        let isReplaced: Bool = isRebuilt || isRescheduled || pipelines != self.pipelines
        (self.content, self.configuration, self.context) = (content, configuration, context)
        (self.budget, self.renderActivity, self.pipelines) = (budget, renderActivity, pipelines)
        switch (isRebuilt, isRescheduled) {
        case (true, _): enter(.empty)
        case (false, true): renderer.stop()
        case (false, false): break
        }
        reconcile(isReplaced ? .program : change)
    }

    public func requestRedraw() {
        ring = ring?.failure == nil ? ring : nil
        reconcile(.program)
    }

    public func tearDown() {
        windowObservation = nil
        enter(.empty)
    }

    func follow(_ frame: SurfaceFrame?) {
        let last = exchange(&lead, with: frame.map(SurfaceLead.init))?.frame
        let (left, joined) = last?.owner === frame?.owner ? (nil, nil) : (last, frame)
        left?.leads(false)
        joined?.leads(true)
    }

    // --- [VIEW_EVENTS]

    public override func layout() {
        super.layout()
        reconcile()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch unsafe window {
        case let current? where newWindow !== current: tearDown()
        case .some, nil: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservation = unsafe window.map { window in
            WindowObservation(for: window) { [weak self] event, _ in
                switch event {
                case .changedOcclusion, .miniaturized, .deminiaturized, .changedScreen, .screenParametersChanged, .changedBackingProperties, .becameKey, .resignedKey: self?.reconcile()
                case .willClose: self?.enter(.empty)
                default: break
                }
            }
        }
        reconcile()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        reconcile()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        reconcile()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reconcile()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        reconcile(.look)
    }

    // --- [STATE]

    private func reconcile(_ change: SurfaceDemand.Change = .unchanged) {
        enter(retention.next(isShown: isShown, permitsShaders: budget.permitsShaders, hiddenRetention: configuration.hiddenRetention))
        switch metalLayer {
        case let layer?:
            configure(layer)
            attach(layer)
        case nil: break
        }
        prepare(again: change != .unchanged)
        renderer.update(snapshot, change, on: mount)
        publishStatus()
        (renderer.awaitsFrame ? nil : lead)?.present()
    }

    private var mount: (layer: CAMetalLayer, ring: FrameRing, session: ComputeEffectSession)? {
        switch (metalLayer, ring?.success, computeSession) {
        case (let layer?, let ring?, let session?): (layer: layer, ring: ring, session: session)
        case (nil, _, _), (_, nil, _), (_, _, nil): nil
        }
    }

    private var snapshot: SurfaceSnapshot<State> {
        let cadence = content.cadence.resolved(in: budget)
        let rangePreference = shown.dynamicRangePreference ?? .standard
        let drawn = context.with { drawn in drawn.headroom = rangePreference == .standard ? 1 : max(1, capabilities?.currentHeadroom ?? 1) }
        let peak = capabilities.flatMap { display in display.referenceHeadroom > 0 ? Float(display.resolvedHeadroom(for: shown.pixels, dynamicRange: rangePreference)) : nil }
        let range =
            capabilities?.resolvedFrameRateRange(for: configuration, renderActivity: renderActivity, budget: budget)
            ?? configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        let rate = Double(range.preferred ?? range.maximum)
        let interval: TimeInterval? = rate > 0 ? 1 / rate : capabilities.map { shown in 1 / Double(shown.maximumFramesPerSecond) }
        let latency = configuration.resolvedFrameLatency(for: cadence, isPressed: context.interaction.isPressed).rawValue
        let isObserved: Bool = cadence != .display || onPresentation != nil || lead != nil
        return SurfaceSnapshot(
            content: content, configuration: shown, context: drawn, budget: budget, activity: renderActivity, clock: clock, lead: lead, playback: SurfaceLink.Playback(range: range, latency: latency),
            interval: interval, extent: canSubmit ? drawableSize : nil, referencePeak: peak, size: bounds.size, drawn: drawnSize, layer: layerCount, isObserved: isObserved)
    }

    // --- [LAYER]

    private func device(of layer: CAMetalLayer) throws(RenderingError) -> any MTLDevice {
        switch content.device ?? layer.preferredDevice ?? layer.device {
        case let device?: device
        case nil: try Renderer.shared.device
        }
    }

    private func configure(_ layer: CAMetalLayer) {
        switch Result(catching: { () throws(RenderingError) in try device(of: layer) }) {
        case .failure(let error): ring = .failure(error)
        case .success(let device):
            let display = SurfaceCapabilities(device: device, screen: unsafe window?.screen)
            let enlarges = reconstruction_support_read(device).enlargement.metal4 != 0
            let settings = display.resolved(configuration, budget: budget, isFocused: unsafe window?.isKeyWindow ?? true, enlarges: enlarges)
            let scale = unsafe window?.backingScaleFactor ?? 1
            let whole = bounds.size.surfacePixels(at: scale)
            let drawn = whole.surfacePixels(at: configuration.resolution(for: content.cadence.resolved(in: budget), budget: budget))
            let pixels = settings.upscaling == .spatial ? whole : drawn
            let headroom = display.resolvedHeadroom(for: settings.pixels, dynamicRange: settings.dynamicRangePreference ?? .standard)
            switch layer.device {
            case let held? where held !== device: release()
            case .some, nil: break
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (settings != shown || layer.device !== device || capabilities != display ? layer : nil)?.show(settings, on: device, headroom: headroom, reference: display.referenceHeadroom > 0)
            (layer.frame != bounds || layer.contentsScale != scale || drawableSize != pixels ? layer : nil)?.place(in: bounds, at: scale, holding: pixels)
            CATransaction.commit()
            (capabilities, shown, drawableSize, drawnSize) = (display, settings, pixels, drawn)
        }
    }

    private func attach(_ drawn: CAMetalLayer) {
        let isAttached = drawn.superlayer != nil && ring != nil
        switch isAttached || ring?.failure != nil ? nil : drawn.device {
        case let device?:
            let opened = Result { () throws(RenderingError) in
                let held =
                    switch ring?.success {
                    case let ring?: ring
                    case nil: try FrameRing(device: device, depth: configuration.ringDepth, label: configuration.label)
                    }
                try held.residency.attachLayer(drawn, owner: self, evictable: false)
                return held
            }
            (ring, computeSession) = (opened, opened.success.map { ring in computeSession ?? ComputeEffectSession(ring: ring) })
            (opened.failure == nil ? layer : nil)?.addSublayer(drawn)
        case nil: break
        }
    }

    private func detach() {
        renderer.stop()
        switch metalLayer {
        case let layer?: ring?.success?.residency.detachLayer(layer)
        case nil: break
        }
    }

    private func release() {
        detach()
        preparation.cancel()
        (ring, computeSession) = (nil, nil)
    }

    private func enter(_ next: SurfaceRetention) {
        let last = exchange(&retention, with: next)
        switch (last, next) {
        case _ where last == next: break
        case (_, .held):
            rest.take()?.cancel()
            metalLayer = metalLayer ?? CAMetalLayer()
        case (_, .leaving(let time)):
            rest?.cancel()
            rest = Task { [weak self] in await SurfaceRetention.wait(for: time, clock: SuspendingClock(), pressure: MemoryPressure.levels()) { event in self?.enter(event) } }
        case (_, .rested): releaseDrawables()
        case (_, .empty):
            rest.take()?.cancel()
            releaseDrawables()
            release()
        }
        publishStatus()
    }

    private func releaseDrawables() {
        detach()
        metalLayer.take()?.removeFromSuperlayer()
        (drawableSize, drawnSize, layerCount, lastPresented) = (.zero, .zero, layerCount &+ 1, nil)
        shownObserver.take()?(nil)
    }

    // --- [PREPARATION]

    private func prepare(again: Bool) {
        let device = pipelines.isEmpty || ring?.success == nil ? nil : metalLayer?.device
        let format = (capabilities?.referenceHeadroom ?? 0) > 0 ? shown.pixels.pixelFormat(for: .working) : shown.pixels.drawablePixelFormat
        preparation.prepare(pipelines, on: device, as: format, again: again) { [weak self] in self?.reconcile() }
    }

    // --- [EVENTS]

    private func receive(_ event: SurfaceEvent<State>) {
        switch event {
        case .status(let next):
            onStatusChange?(next)
            (next.error == nil ? nil : shownObserver.take())?(nil)
        case .skipped(let lead): lead.present()
        case .changed(let failure):
            publishStatus(failure)
            switch ring?.success {
            case let ring? where ring.needsReplacement && !renderer.isRecovering:
                release()
                reconcile()
            case .some, nil: break
            }
            publishStatus()
        case .presented(let shown, let drawable, let attempt, let drawn, let layer, let clears) where layer == layerCount:
            let moment = shown.presented.flatMap { moment in moment > 0 && moment.isFinite ? moment : nil }
            let order = moment.map { moment in (moment: moment, drawable: drawable) }
            let isLate = lastPresented.map { last in order.map { order in order <= last } ?? (drawable <= last.drawable) } ?? false
            let isDropped = order == nil && !isLate && !renderer.retry(attempt)
            lastPresented = isLate ? lastPresented : order ?? lastPresented
            (!isLate && order != nil || isDropped ? drawn : nil)?.present()
            switch (isLate, order == nil, clears) {
            case (true, _, _): break
            case (false, false, true): (shownObserver.take() ?? onPresentation)?(nil)
            case (false, let isMissed, _):
                shownObserver = isMissed ? shownObserver : onPresentation
                onPresentation?(SurfacePresentation(state: shown.state, frame: shown.frame, target: shown.target, presented: moment, gpu: attempt.gpuDuration))
            }
        case .presented: break
        }
    }

    private func publishStatus(_ reported: RenderingError? = nil) {
        let failure = reported ?? lastPipelineError
        let isPreparing: Bool = !pipelines.isEmpty && preparation.isRunning
        let current: MetalSurfaceStatus =
            switch (ring?.success, failure) {
            case (nil, let error?): .unavailable(error)
            case (.some, let error?): .faulted(error)
            case (_, nil) where isPreparing: .preparing
            case (.some, nil): canSubmit ? capabilities.map { shown in MetalSurfaceStatus.active(shown) } ?? .idle : .paused
            case (nil, nil): .idle
            }
        let next = renderer.isRecovering && failure == nil ? status : current
        let changed = next == status ? nil : next
        status = next
        switch changed {
        case let status?: events.yield(.status(status))
        case nil: break
        }
        (failure == nil ? nil : lead)?.present()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CAMetalLayer {
    fileprivate func show(_ settings: MetalSurfaceConfiguration, on device: any MTLDevice, headroom: CGFloat, reference: Bool) {
        let (metadata, range) = (settings.toneMapping.metadata, settings.dynamicRangePreference ?? .standard)
        self.device = device
        (name, pixelFormat, colorspace) = (settings.label, settings.pixels.drawablePixelFormat, settings.pixels.drawableColorSpace.cgColorSpace)
        wantsExtendedDynamicRangeContent = metadata != nil || range != .standard
        (edrMetadata, preferredDynamicRange, contentsHeadroom) = (metadata, range, metadata == nil ? headroom : 0)
        toneMapMode = reference ? .never : metadata != nil || range == .standard ? .automatic : .ifSupported
        (presentsWithTransaction, framebufferOnly) = (settings.presentsWithTransaction, settings.drawableAccess == .renderAttachment)
        (maximumDrawableCount, contentsGravity, isOpaque) = (settings.ringDepth.rawValue, settings.contentsGravity, settings.isOpaque)
    }

    fileprivate func place(in bounds: CGRect, at scale: CGFloat, holding pixels: CGSize) { (frame, contentsScale, drawableSize) = (bounds, scale, pixels) }
}
