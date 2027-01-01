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
    private var content: MetalSurfaceContent<State>
    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var resolveBudget: (SurfaceCapabilities?) -> EffectBudget
    private var renderActivity: RenderActivity
    private var pipelines: Set<EffectLibrary.Pipeline>
    private var shown: MetalSurfaceConfiguration
    private var drawableSize = CGSize.zero
    private var drawnSize = CGSize.zero
    private var resources: Result<(ring: FrameRing, session: ComputeEffectSession), RenderingError>?
    private var preparation: (format: MTLPixelFormat, task: Task<Void, Never>, result: Result<Renderer, RenderingError>?, observer: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?)?
    private var unavailable: RenderingError?
    private var retention = SurfaceRetention.empty
    private var rest: Task<Void, Never>?
    private var windowObservation: WindowObservation?
    private var lastPresented: (moment: CFTimeInterval, drawable: Int)?
    private var shownObserver: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    private var published: (generation: UInt64, status: MetalSurfaceStatus)?
    private let events: AsyncStream<SurfaceEvent<State>>.Continuation
    private let renderer: SurfaceRenderer<State>
    private var lead: SurfaceLead?

    var isInView = true
    var clock: EffectClock?
    var onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    var onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?

    public private(set) var metalLayer: CAMetalLayer?
    public var computeSession: ComputeEffectSession? { resources?.success?.session }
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
        resolveBudget = { _ in budget }
        renderer = SurfaceRenderer(pacing: configuration.pacing, reportingTo: events)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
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

    private var isShown: Bool {
        let isAttached: Bool = isInView && !isHiddenOrHasHiddenAncestor
        return unsafe isAttached && window?.occlusionState.contains(.visible) == true && window?.isMiniaturized == false
    }

    private var ring: FrameRing? { resources?.success?.ring }

    private var canSubmit: Bool {
        let hasSize: Bool = drawableSize.width > 0 && drawableSize.height > 0
        return isShown && hasSize && !renderActivity.isPaused && budget.permitsShaders && unavailable == nil && (pipelines.isEmpty || preparation?.result?.success != nil) && ring != nil
    }

    // --- [CHANGES]

    public func update(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration, context: EffectContext, budget: EffectBudget, renderActivity: RenderActivity,
        pipelines: Set<EffectLibrary.Pipeline> = []
    ) { update(content: content, configuration: configuration, context: context, budget: { _ in budget }, renderActivity: renderActivity, pipelines: pipelines) }

    func update(
        content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration, context: EffectContext, budget: @escaping (SurfaceCapabilities?) -> EffectBudget, renderActivity: RenderActivity,
        pipelines: Set<EffectLibrary.Pipeline>
    ) {
        let isMoved = content.device !== self.content.device || content.renderer !== self.content.renderer
        let isRescheduled = content.program.execution != self.content.program.execution
        let isRebuilt: Bool = isMoved || configuration.ringDepth != self.configuration.ringDepth
        let change = isRebuilt || isRescheduled || pipelines != self.pipelines ? .program : content.change(after: self.content)
        (self.content, self.configuration, self.context) = (content, configuration, context)
        (resolveBudget, self.renderActivity, self.pipelines) = (budget, renderActivity, pipelines)
        switch change {
        case .program where isRebuilt: enter(.empty)
        case .program where isRescheduled:
            preparation.take()?.task.cancel()
            renderer.stop()
        case .program: preparation.take()?.task.cancel()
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
        windowObservation = nil
        enter(.empty)
        follow(nil)
    }

    func follow(_ frame: SurfaceFrame?) {
        let last = exchange(&lead, with: frame.map { frame in SurfaceLead(frame) })?.frame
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
        case let current? where newWindow !== current:
            windowObservation = nil
            enter(.empty)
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

    // --- [RECONCILIATION]

    private var snapshot: SurfaceSnapshot<State> {
        let cadence = content.cadence.resolved(in: budget)
        let rangePreference = shown.dynamicRangePreference ?? .standard
        let drawn = context.with { drawn in drawn.headroom = rangePreference == .standard ? 1 : max(1, capabilities?.currentHeadroom ?? 1) }
        let peak = shown.usesReferenceHeadroom ? capabilities.map { display in Float(display.resolvedHeadroom(for: shown.pixels, dynamicRange: rangePreference)) } : nil
        let range = configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget, maximum: capabilities?.maximumFramesPerSecond)
        let rate = Double(range.preferred ?? range.maximum)
        let interval: TimeInterval? = rate > 0 ? 1 / rate : capabilities.map { shown in 1 / Double(shown.maximumFramesPerSecond) }
        let latency = configuration.resolvedFrameLatency(for: cadence, isPressed: context.interaction.isPressed).rawValue
        var prepared = content
        prepared.renderer = preparation?.result?.success ?? content.renderer
        return SurfaceSnapshot(
            content: prepared, configuration: shown, context: drawn, budget: budget, activity: renderActivity, clock: clock, lead: lead, playback: SurfaceLink.Playback(range: range, latency: latency),
            interval: interval, extent: canSubmit ? drawableSize : nil, referencePeak: peak, size: bounds.size, drawn: drawnSize, onPresentation: onPresentation, onStatusChange: onStatusChange)
    }

    private func reconcile(_ change: SurfaceDemand.Change = .unchanged) {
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
        switch (metalLayer, selected, display) {
        case (let layer?, let device?, let display?): configure(layer, on: device, for: display)
        default: break
        }
        prepare(again: change != .unchanged)
        renderer.update(snapshot, change, on: metalLayer, resources: resources?.success)
        publishStatus()
        (renderer.awaitsFrame ? nil : lead)?.present()
    }

    private func prepare(again: Bool) {
        let format = shown.usesReferenceHeadroom ? shown.pixels.pixelFormat(for: .working) : shown.pixels.drawablePixelFormat
        switch ring {
        case _ where pipelines.isEmpty || metalLayer == nil: preparation.take()?.task.cancel()
        case nil: preparation.take()?.task.cancel()
        case .some where preparation?.format == format && !(again && preparation?.result?.failure != nil): break
        case let ring?:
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

    private func configure(_ layer: CAMetalLayer, on device: any MTLDevice, for display: SurfaceCapabilities) {
        let enlarges = configuration.upscaling == .spatial && reconstruction_support_read(device).enlargement.metal4 != 0
        let settings = display.resolved(configuration, budget: budget, isFocused: unsafe window?.isKeyWindow ?? true, enlarges: enlarges)
        let scale = unsafe window?.backingScaleFactor ?? 1
        let whole = bounds.size.surfacePixels(at: scale)
        let drawn = whole.surfacePixels(at: configuration.resolution(for: content.cadence.resolved(in: budget), budget: budget))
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
            switch (layer.frame, layer.contentsScale, drawableSize) {
            case (bounds, scale, pixels): break
            default: layer.place(in: bounds, at: scale, holding: pixels)
            }
        }
        (capabilities, shown, drawableSize, drawnSize) = (display, settings, pixels, drawn)
        switch (resources, layer.superlayer) {
        case (.success?, .some), (.failure?, _): break
        case (let opened, let parent):
            resources = Result { () throws(RenderingError) in
                let held: (ring: FrameRing, session: ComputeEffectSession)
                switch opened?.success {
                case let ready?: held = ready
                case nil:
                    let ring = try FrameRing(device: device, depth: configuration.ringDepth, label: configuration.label)
                    held = (ring, ComputeEffectSession(ring: ring))
                }
                try held.ring.residency.attachLayer(layer, owner: self, evictable: false)
                return held
            }
            switch (resources, parent) {
            case (.success?, nil): self.layer?.addSublayer(layer)
            default: break
            }
        }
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
            (drawableSize, drawnSize, lastPresented) = (.zero, .zero, nil)
            shownObserver.take()?(nil)
            publishStatus()
        }
    }

    // --- [EVENTS]

    private func receive(_ event: SurfaceEvent<State>) {
        switch event {
        case .status(let next, let generation, let observer) where generation == renderer.generation: deliver(next, to: observer)
        case .skipped(let lead, let attempt) where attempt.generation == renderer.generation: lead.present()
        case .changed(let failure, let attempt, let affected) where affected === ring:
            let generation = renderer.generation
            let current = attempt.generation == generation ? attempt : nil
            publishStatus(current == nil ? nil : failure, for: current)
            switch ring {
            case let held? where held === affected && generation == renderer.generation && held.needsReplacement && !renderer.isRecovering:
                release()
                reconcile()
            case let held? where held === affected && generation == renderer.generation: publishStatus(for: current)
            case .some, nil: break
            }
        case .presented(var shown, let drawable, let attempt, let drawn, let observer, let clears) where attempt.generation == renderer.generation:
            let order = shown.presented.map { moment in (moment: moment, drawable: drawable) }
            let isLate = lastPresented.map { last in order.map { order in order <= last } ?? (drawable <= last.drawable) } ?? false
            let isDropped = order == nil && !isLate && !renderer.retry(attempt)
            lastPresented = isLate ? lastPresented : order ?? lastPresented
            let leader = !isLate && order != nil || isDropped ? drawn : nil
            switch order {
            case _ where isLate: break
            case .some where clears: (shownObserver.take() ?? observer)?(nil)
            case .some, nil:
                shownObserver = order == nil ? shownObserver : observer
                shown.gpu = attempt.gpuDuration
                observer?(shown)
            }
            (renderer.generation == attempt.generation ? leader : nil)?.present()
        case .presented, .changed, .status, .skipped: break
        }
    }

    private func deliver(_ next: MetalSurfaceStatus, to observer: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?) {
        status = next
        let release = next.error == nil ? nil : shownObserver.take()
        observer?(next)
        release?(nil)
    }

    private func publishStatus(_ reported: RenderingError? = nil, for attempt: SurfaceAttempt? = nil) {
        let failure = reported ?? lastPipelineError
        let isPreparing = preparation != nil && preparation?.result == nil
        let current: MetalSurfaceStatus =
            switch (ring, failure) {
            case (nil, let error?): .unavailable(error)
            case (.some, let error?): .faulted(error)
            case (_, nil) where isPreparing: .preparing
            case (.some, nil): canSubmit ? capabilities.map { shown in MetalSurfaceStatus.active(shown) } ?? .idle : .paused
            case (nil, nil): .idle
            }
        let next = renderer.isRecovering && failure == nil ? status : current
        let generation = renderer.generation
        let changed = published?.generation != generation || published?.status != next
        published = (generation, next)
        let pending = failure == nil ? nil : lead
        switch attempt {
        case _ where !changed: break
        case let attempt?: deliver(next, to: attempt.onStatusChange)
        case nil:
            status = next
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
