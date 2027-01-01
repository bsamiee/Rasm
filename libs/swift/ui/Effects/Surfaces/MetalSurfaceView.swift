public import AppKit
internal import Concurrency
internal import Containers
internal import Desktop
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
    private enum Visibility { case dismantled, hidden, visible }

    private var content: MetalSurfaceContent<State>
    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var resolveBudget: (SurfaceCapabilities?) -> EffectBudget
    private var renderActivity: RenderActivity
    private var pipelines: Set<EffectLibrary.Pipeline>
    private var shown: MetalSurfaceConfiguration
    private var resources: Result<(ring: FrameRing, session: ComputeEffectSession), RenderingError>?
    private var preparation: (format: MTLPixelFormat, task: Task<Void, Never>, result: Result<Renderer, RenderingError>?, observer: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?)?
    private var unavailable: RenderingError?
    private var retention = SurfaceRetention.empty
    private var rest: Task<Void, Never>?
    private var windowObservation: WindowObservation?
    private var visibility = Visibility.hidden
    private var lastPresented: (moment: CFTimeInterval, drawable: Int)?
    private var shownObserver: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    private var published: (generation: UInt64, status: MetalSurfaceStatus)?
    private let events: AsyncStream<SurfaceEvent<State>>.Continuation
    private let renderer: SurfaceRenderer<State>
    private var lead: SurfaceLead?

    var isInView = true
    var clock: EffectClock?

    public var onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    public var onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?
    public private(set) var metalLayer: CAMetalLayer?
    public var computeSession: ComputeEffectSession? { resources?.success?.session }
    public private(set) var capabilities: SurfaceCapabilities?
    public var status: MetalSurfaceStatus { published?.status ?? .idle }

    public init(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), context: EffectContext = .idle, budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active, pipelines: Set<EffectLibrary.Pipeline> = []
    ) {
        let (stream, events) = AsyncStream.makeStream(of: SurfaceEvent<State>.self)
        (self.content, self.configuration, self.context) = (content, configuration, context)
        (self.budget, self.renderActivity, self.pipelines) = (budget, renderActivity, pipelines)
        (self.shown, self.events) = (configuration, events)
        resolveBudget = { _ in budget }
        renderer = SurfaceRenderer(pacing: configuration.pacing, reportingTo: events)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        Task<Void, Never> { @MainActor [weak self] in await stream.forEach { event in self?.receive(event) } }
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        onStatusChange = nil
        tearDown()
        events.finish()
    }

    public var lastPipelineError: RenderingError? { unavailable ?? preparation?.result?.failure ?? resources?.failure ?? renderer.error }
    public var currentPacing: FramePacing { renderer.pacing }

    private var isShown: Bool { isInView && visibility == .visible && !isHiddenOrHasHiddenAncestor }
    private var ring: FrameRing? { resources?.success?.ring }

    // --- [CHANGES]

    public func update(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity,
        pipelines: Set<EffectLibrary.Pipeline> = []
    ) { update(content: content, configuration: configuration, context: context, budget: { _ in budget }, renderActivity: renderActivity, pipelines: pipelines) }

    func update(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration, context: EffectContext, budget: @escaping (SurfaceCapabilities?) -> EffectBudget, renderActivity: RenderActivity,
        pipelines: Set<EffectLibrary.Pipeline>
    ) {
        switch visibility {
        case .dismantled: observeWindow()
        case .visible, .hidden: break
        }
        let isMoved = content.device !== self.content.device || content.renderer !== self.content.renderer
        let isRescheduled = content.program.execution != self.content.program.execution
        let isRebuilt: Bool = isMoved || configuration.ringDepth != self.configuration.ringDepth
        let change = isRebuilt || isRescheduled || pipelines != self.pipelines ? .program : content.change(after: self.content)
        (self.content, self.configuration, self.context) = (content, configuration, context)
        (resolveBudget, self.renderActivity, self.pipelines) = (budget, renderActivity, pipelines)
        switch change {
        case .program where isRebuilt: enter(.empty)
        case .program:
            preparation.take()?.task.cancel()
            (isRescheduled ? renderer : nil)?.stop()
        case .unchanged, .look, .value, .target, .size: break
        }
        reconcile(change)
    }

    public func requestRedraw() {
        preparation.take()?.task.cancel()
        resources = resources?.failure == nil ? resources : nil
        reconcile(.program)
    }

    public func tearDown() {
        let departed = lead.take()
        (windowObservation, visibility, unavailable, published) = (nil, .dismantled, nil, nil)
        renderer.stop(.target)
        enter(.empty)
        departed?.frame.leads(false)
    }

    func follow(_ frame: SurfaceFrame?) {
        let next = frame.map { SurfaceLead($0) }
        let previous = exchange(&lead, with: next)
        let (left, joined) = previous?.frame.owner === frame?.owner ? (nil, nil) : (previous, next)
        left?.frame.leads(false)
        (lead === joined ? joined : nil)?.frame.leads(true)
    }

    // --- [VIEW_EVENTS]

    public override func layout() {
        super.layout()
        reconcile()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch unsafe window {
        case let current? where newWindow !== current && visibility != .dismantled:
            (windowObservation, visibility) = (nil, .hidden)
            enter(.empty)
        case .some, nil: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        switch visibility {
        case .dismantled: break
        case .visible, .hidden:
            observeWindow()
            reconcile()
        }
    }

    private func observeWindow() {
        let attached = unsafe window
        windowObservation = attached.map { window in
            WindowObservation(for: window) { [weak self] event, state in
                let next: Visibility = event != .willClose && state.visibility.isEffectivelyVisible ? .visible : .hidden
                let changed = self?.visibility != next
                self?.visibility = next
                switch event {
                case .willClose: self?.enter(.empty)
                case .changedScreen, .screenParametersChanged, .changedBackingProperties, .becameKey, .resignedKey: self?.reconcile()
                case _ where changed: self?.reconcile()
                default: break
                }
            }
        }
        visibility = attached.map { WindowObserver.observing($0).currentState.visibility.isEffectivelyVisible } == true ? .visible : .hidden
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

    // --- [RECONCILIATION]

    private func reconcile(_ change: SurfaceDemand.Change = .unchanged) {
        switch visibility {
        case .dismantled: return
        case .visible, .hidden: break
        }
        let selected = content.device ?? content.renderer?.device ?? metalLayer?.preferredDevice ?? metalLayer?.device ?? Renderer.defaultDevice
        let display = selected.map { device in SurfaceCapabilities(device: device, screen: unsafe window?.screen) }
        budget = resolveBudget(display)
        unavailable =
            switch selected {
            case nil: .unavailable(.device)
            case .some where display?.supportsMetal4 == false: .metal4Unsupported
            case let device? where content.renderer.map({ $0.device !== device }) == true: .unmet(.sameDevice)
            case .some: nil
            }
        enter(retention.next(isShown: isShown, permitsShaders: budget.permitsShaders && unavailable == nil, hiddenRetention: configuration.hiddenRetention))
        let frame: SurfaceSnapshot<State>? =
            switch (metalLayer, selected, display) {
            case (let layer?, let device?, let display?) where isShown: configure(layer, on: device, for: display, change: change)
            default: nil
            }
        switch (frame, metalLayer, resources) {
        case (let active?, let layer?, .success(let ready)?): renderer.update(active, change, on: layer, resources: ready)
        default:
            (isShown || preparation?.result?.success != nil ? nil : preparation.take())?.task.cancel()
            renderer.stop(change)
        }
        publishStatus()
        (renderer.awaitsFrame ? nil : lead)?.present()
    }

    private func prepare(on ring: FrameRing, again: Bool) {
        let format = shown.usesReferenceHeadroom ? shown.pixels.pixelFormat(for: .working) : shown.pixels.drawablePixelFormat
        switch preparation {
        case _ where pipelines.isEmpty: break
        case let current? where current.format == format && !(again && current.result?.failure != nil): break
        default:
            preparation.take()?.task.cancel()
            let task = Task<Void, Never> { [weak self, pipelines, supplied = content.renderer] in
                let result = await Result { () async throws(RenderingError) in try await EffectLibrary.prepare(pipelines, device: ring.device, format: format, on: supplied) }
                switch self {
                case let view? where !Task.isCancelled && view.ring === ring:
                    view.preparation?.result = result
                    view.reconcile()
                default: break
                }
            }
            preparation = (format, task, nil, onStatusChange)
        }
    }

    // --- [LAYER]

    private func configure(_ layer: CAMetalLayer, on device: any MTLDevice, for display: SurfaceCapabilities, change: SurfaceDemand.Change) -> SurfaceSnapshot<State>? {
        let enlarges = configuration.upscaling == .spatial && device.reconstructionSupport.enlargement.supports(.metal4)
        let settings = display.resolved(configuration, budget: budget, isFocused: unsafe window?.isKeyWindow ?? true, enlarges: enlarges)
        let scale = unsafe window?.backingScaleFactor ?? 1
        let whole = bounds.size.surfacePixels(at: scale)
        let cadence = content.cadence.resolved(in: budget)
        let drawn = whole.surfacePixels(at: configuration.resolution(for: cadence, budget: budget))
        let pixels = settings.upscaling == .spatial ? whole : drawn
        let headroom = display.resolvedHeadroom(for: settings.pixels, dynamicRange: settings.dynamicRangePreference ?? .standard, usesReferenceHeadroom: settings.usesReferenceHeadroom)
        switch ring?.device ?? layer.device {
        case let held? where held !== device: release()
        case .some, nil: break
        }
        CATransaction.withoutActions {
            switch layer.device {
            case let active? where active === device && capabilities == display && shown == settings: break
            case .some, nil: layer.show(settings, on: device, headroom: headroom)
            }
            switch (layer.frame, layer.contentsScale, layer.drawableSize) {
            case (bounds, scale, pixels): break
            default: layer.place(in: bounds, at: scale, holding: pixels)
            }
        }
        (capabilities, shown) = (display, settings)
        switch (resources, layer.superlayer) {
        case (.success?, .some), (.failure?, _): break
        case (let opened, let parent):
            resources = Result { () throws(RenderingError) in
                let ring =
                    switch opened?.success {
                    case let ready?: ready.ring
                    case nil: try FrameRing(device: device, depth: configuration.ringDepth, label: configuration.label)
                    }
                try ring.residency.attachLayer(layer, owner: self, evictable: false)
                return (ring, opened?.success?.session ?? ComputeEffectSession(ring: ring))
            }
            switch (resources, parent) {
            case (.success?, nil): self.layer?.addSublayer(layer)
            default: break
            }
        }
        switch ring {
        case let ring? where !renderActivity.isPaused && cadence != .request(nil) && pixels.width > 0 && pixels.height > 0: prepare(on: ring, again: change != .unchanged)
        default:
            (preparation?.result?.success == nil ? preparation.take() : nil)?.task.cancel()
            return nil
        }
        switch preparation?.result?.success {
        case nil where !pipelines.isEmpty: return nil
        case .some, nil: break
        }
        let range = display.resolvedFrameRateRange(for: settings, renderActivity: renderActivity, budget: budget)
        let rate = Double(range.preferred ?? range.maximum)
        let interval = 1 / (rate > 0 ? rate : Double(display.maximumFramesPerSecond))
        let latency = settings.resolvedFrameLatency(for: cadence, isPressed: context.interaction.isPressed).rawValue
        var prepared = content
        prepared.renderer = preparation?.result?.success ?? content.renderer
        let drawing = context.with { $0.headroom = Float(headroom) }
        return SurfaceSnapshot(
            content: prepared, configuration: settings, context: drawing, budget: budget, activity: renderActivity, clock: clock, lead: lead,
            playback: SurfaceLink.Playback(range: range, latency: latency), interval: interval, extent: pixels, referencePeak: settings.usesReferenceHeadroom ? drawing.headroom : nil,
            size: bounds.size, drawn: drawn, onPresentation: onPresentation, onStatusChange: onStatusChange)
    }

    private func release(discardingSession: Bool = true) {
        renderer.stop()
        switch metalLayer {
        case let layer?: ring?.residency.detachLayer(layer)
        case nil: break
        }
        preparation.take()?.task.cancel()
        ring?.releaseIdleMemory()
        resources = discardingSession || ring == nil ? nil : resources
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
        case (_, .rested), (_, .empty):
            (next == .empty ? rest.take() : nil)?.cancel()
            release(discardingSession: next == .empty)
            metalLayer.take()?.removeFromSuperlayer()
            lastPresented = nil
            let clear = shownObserver.take()
            publishStatus()
            clear?(nil)
        }
    }

    // --- [EVENTS]

    private func receive(_ event: SurfaceEvent<State>) {
        switch event {
        case .transaction(let present): present()
        case .status(let next, let generation, let observer) where generation == renderer.generation && visibility != .dismantled: observer?(next)
        case .skipped(let drawn, let attempt) where attempt.generation == renderer.generation:
            drawn.present()
            (attempt.generation == renderer.generation && !renderer.awaitsFrame ? lead : nil)?.present()
        case .changed(let failure, let attempt, let affected) where affected === ring && attempt.generation == renderer.generation:
            publishStatus(failure, for: attempt)
            switch ring {
            case let current? where current === affected && attempt.generation == renderer.generation && current.needsReplacement && !renderer.isRecovering:
                release()
                reconcile()
            default: break
            }
        case .presented(var shown, let drawable, let attempt, let drawn, let observer, let clears) where attempt.generation == renderer.generation:
            let order = shown.presented.map { moment in (moment: moment, drawable: drawable) }
            let isLate = order.flatMap { order in lastPresented.map { order <= $0 } } ?? false
            let settled = renderer.settle(attempt, presentedAt: shown.presented)
            switch order {
            case .some where isLate: return
            case let order? where clears:
                lastPresented = order
                (shownObserver.take() ?? observer)?(nil)
            case .some, nil:
                lastPresented = order ?? lastPresented
                shownObserver = order == nil ? shownObserver : observer
                shown.gpu = attempt.gpuDuration
                observer?(shown)
            }
            (settled && renderer.generation == attempt.generation ? drawn : nil)?.present()
            (settled && renderer.generation == attempt.generation && !renderer.awaitsFrame ? lead : nil)?.present()
        case .presented, .changed, .status, .skipped: break
        }
    }

    private func publishStatus(_ reported: RenderingError? = nil, for attempt: SurfaceAttempt? = nil) {
        let failure = reported ?? lastPipelineError
        let isPreparing = preparation != nil && preparation?.result == nil
        let current: MetalSurfaceStatus =
            switch (ring, failure) {
            case (nil, let error?): .unavailable(error)
            case (.some, let error?): .faulted(error)
            case (_, nil) where isPreparing: .preparing
            case (.some, nil): renderer.isRunning ? capabilities.map(MetalSurfaceStatus.active) ?? .idle : .paused
            case (nil, nil): .idle
            }
        let next = renderer.isRecovering && failure == nil ? status : current
        let generation = renderer.generation
        switch published {
        case _ where visibility == .dismantled: return
        case let last? where last.generation == generation && last.status == next: return
        default: published = (generation, next)
        }
        let pending = failure == nil ? nil : lead
        switch attempt {
        case let attempt?: attempt.onStatusChange?(next)
        case nil:
            let observer = preparation?.result?.failure == nil ? onStatusChange : preparation?.observer
            events.yield(.status(next, generation: generation, observer: observer))
        }
        (renderer.generation == generation ? pending : nil)?.present()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CAMetalLayer {
    fileprivate func show(_ settings: MetalSurfaceConfiguration, on device: any MTLDevice, headroom: CGFloat) {
        let (metadata, range) = (settings.toneMapping.metadata, settings.dynamicRangePreference ?? .standard)
        self.device = device
        (name, pixelFormat, colorspace) = (settings.label, settings.pixels.drawablePixelFormat, settings.pixels.drawableColorSpace.cgColorSpace)
        wantsExtendedDynamicRangeContent = metadata != nil || range != .standard
        (edrMetadata, preferredDynamicRange, contentsHeadroom) = (metadata, range, metadata == nil ? headroom : 0)
        toneMapMode = settings.usesReferenceHeadroom ? .never : metadata != nil || range == .standard ? .automatic : .ifSupported
        (presentsWithTransaction, framebufferOnly) = (settings.presentsWithTransaction, settings.drawableAccess == .renderAttachment)
        (maximumDrawableCount, contentsGravity, isOpaque) = (settings.ringDepth.rawValue, settings.contentsGravity, settings.isOpaque)
    }

    fileprivate func place(in bounds: CGRect, at scale: CGFloat, holding pixels: CGSize) { (frame, contentsScale, drawableSize) = (bounds, scale, pixels) }
}
