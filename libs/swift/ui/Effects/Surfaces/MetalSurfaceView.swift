public import AppKit
internal import Concurrency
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
    private struct PreparationKey: Equatable, Sendable {
        let device: UInt64
        let format: MTLPixelFormat
        let pipelines: Set<EffectLibrary.Pipeline>
    }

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
    private var preparation: (key: PreparationKey, work: Task<Void, Never>, result: Result<Renderer, RenderingError>?)?
    private var retention = SurfaceRetention.empty
    private var rest: Task<Void, Never>?
    private var windowObservation: WindowObservation?
    private var layerCount: UInt64 = 0
    private var lastPresentation: (CFTimeInterval, Int)?
    private let events: AsyncStream<SurfaceEvent<State>>.Continuation
    private let renderer: SurfaceRenderer<State>
    private var lead: SurfaceFrame?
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
                playback: SurfaceLink.Playback(range: configuration.preferredFrameRateRange, latency: 1), interval: nil, extent: nil, drawn: .zero, layer: 0, isObserved: false),
            reportingTo: events)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        events.yield(.status(status))
        _ = Task<Void, Never> { @MainActor [weak self] in await stream.forEach { event in self?.receive(event) } }
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        (onPresentation, onStatusChange) = (nil, nil)
        tearDown()
        events.finish()
    }

    public var lastPipelineError: RenderingError? { preparation?.result?.failed ?? ring?.failed ?? renderer.error }

    public var currentPacing: FramePacing { renderer.pacing }

    private var isShown: Bool {
        let isAttached: Bool = isInView && !isHiddenOrHasHiddenAncestor
        return unsafe isAttached && window?.occlusionState.contains(.visible) == true && window?.isMiniaturized == false
    }

    private var isPrepared: Bool { pipelines.isEmpty || preparation?.result?.made != nil }

    private var canSubmit: Bool {
        let hasSize: Bool = drawableSize.width > 0 && drawableSize.height > 0
        return isShown && hasSize && !renderActivity.isPaused && budget.permitsShaders && isPrepared && ring?.made != nil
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
        (isRebuilt ? enter : nil)?(.empty)
        (isRescheduled ? renderer : nil)?.stop()
        reconcile(isReplaced ? .program : change)
    }

    public func requestRedraw() {
        ring = ring?.failed == nil ? ring : nil
        reconcile(.program)
    }

    public func tearDown() {
        windowObservation = nil
        enter(.empty)
    }

    func follow(_ frame: SurfaceFrame?) {
        switch (lead, frame) {
        case (nil, let first?): first.leads(true)
        case (let last?, nil): last.leads(false)
        case (.some, .some), (nil, nil): ()
        }
        lead = frame
    }

    // --- [VIEW_EVENTS]

    public override func layout() {
        super.layout()
        reconcile()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch unsafe window {
        case let current? where newWindow !== current: tearDown()
        default: ()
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
                default: ()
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

    private func reconcile(_ change: SurfaceDemand.Change = .none) {
        enter(retention.next(isShown: isShown, permitsShaders: budget.permitsShaders, hiddenRetention: configuration.hiddenRetention))
        metalLayer.map { layer in
            configure(layer)
            attach(layer)
        }
        prepare(again: change != .none)
        renderer.update(snapshot, change, on: mount)
        publishStatus()
    }

    private var mount: (layer: CAMetalLayer, ring: FrameRing, session: ComputeEffectSession)? {
        switch (metalLayer, ring?.made, computeSession) {
        case (let layer?, let ring?, let session?): (layer: layer, ring: ring, session: session)
        case (nil, _, _), (_, nil, _), (_, _, nil): nil
        }
    }

    private var snapshot: SurfaceSnapshot<State> {
        let cadence = content.cadence.resolved(in: budget)
        let headroom = unsafe shown.dynamicRangePreference == .standard ? 1 : window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
        let drawn = context.with { drawn in
            (drawn.pixelLength, drawn.headroom) = (drawnSize.width > 0 ? bounds.width / drawnSize.width : drawn.pixelLength, Float(headroom))
        }
        let asked = configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        let range = capabilities.map { shown in asked.limited(to: Float(shown.maximumFramesPerSecond)) } ?? asked
        let rate = Double(range.preferred ?? range.maximum)
        let interval: TimeInterval? = rate > 0 ? 1 / rate : capabilities.map { shown in 1 / Double(shown.maximumFramesPerSecond) }
        let latency = configuration.resolvedFrameLatency(for: cadence, isPressed: context.interaction.isPressed).rawValue
        let isObserved: Bool = cadence != .display || onPresentation != nil || lead != nil
        return SurfaceSnapshot(
            content: content, configuration: shown, context: drawn, budget: budget, activity: renderActivity, clock: clock, lead: lead, playback: SurfaceLink.Playback(range: range, latency: latency),
            interval: interval, extent: canSubmit ? drawableSize : nil, drawn: drawnSize, layer: layerCount, isObserved: isObserved)
    }

    // --- [LAYER]

    private func configure(_ layer: CAMetalLayer) {
        let chosen = content.device ?? layer.device ?? layer.preferredDevice ?? MTLCreateSystemDefaultDevice()
        let isFocused = unsafe window?.isKeyWindow ?? true
        _ = chosen.map { device in
            let display = SurfaceCapabilities(device: device, screen: unsafe window?.screen)
            let enlarges = reconstruction_support_read(device).enlargement.metal4 != 0
            let settings = display.resolved(configuration, budget: budget, isFocused: isFocused, enlarges: enlarges)
            let scale = unsafe window?.backingScaleFactor ?? 1
            let share = configuration.resolution(for: content.cadence.resolved(in: budget), budget: budget)
            let whole = CGSize(width: (bounds.width * scale).rounded(.up), height: (bounds.height * scale).rounded(.up))
            let drawn = CGSize(width: (whole.width * share).rounded(.up), height: (whole.height * share).rounded(.up))
            let pixels = settings.upscaling == .spatial ? whole : drawn
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (settings != shown || layer.device !== device ? layer : nil)?.show(settings, on: device, headroom: display.resolvedHeadroom(for: configuration.pixels, dynamicRange: settings.dynamicRangePreference ?? .standard))
            (layer.frame != bounds || layer.contentsScale != scale || drawableSize != pixels ? layer : nil)?.place(in: bounds, at: scale, holding: pixels)
            CATransaction.commit()
            (capabilities, shown, drawableSize, drawnSize) = (display, settings, pixels, drawn)
        }
    }

    private func attach(_ drawn: CAMetalLayer) {
        let isAttached = drawn.superlayer != nil && ring != nil
        let device = isAttached || ring?.failed != nil ? nil : drawn.device
        _ = device.map { device in
            let opened = Result { () throws(RenderingError) in
                let held =
                    switch ring {
                    case .success(let held)?: held
                    case .failure?, nil: try FrameRing(device: device, depth: configuration.ringDepth, label: configuration.label)
                    }
                try held.residency.attachLayer(drawn, owner: self, evictable: false)
                return held
            }
            computeSession = opened.made.map { ring in computeSession ?? ComputeEffectSession(ring: ring) }
            ring = opened
            (opened.failed == nil ? layer : nil)?.addSublayer(drawn)
        }
    }

    private func detach() {
        renderer.stop()
        metalLayer.map { layer in ring?.made?.residency.detachLayer(layer) }
    }

    private func replaceLostRing() {
        detach()
        (ring, computeSession) = (nil, nil)
        reconcile()
    }

    private func enter(_ next: SurfaceRetention) {
        let last = exchange(&retention, with: next)
        switch (last, next) {
        case _ where last == next: ()
        case (_, .held):
            rest.take()?.cancel()
            metalLayer = metalLayer ?? CAMetalLayer()
        case (_, .leaving(let time)):
            rest?.cancel()
            rest = Task<Void, Never> { [weak self] in
                let shortage = { @Sendable () async -> MemoryPressure? in await MemoryPressure.levels().first { level in level >= .warning } }
                let isShort = await Task.withDeadline(in: time, shortage) != nil
                self?.settle(isMemoryShort: isShort)
                _ = await isShort ? nil : shortage()
                self?.settle(isMemoryShort: true)
            }
        case (_, .rested): releaseDrawables()
        case (_, .empty):
            rest.take()?.cancel()
            releaseDrawables()
            preparation.take()?.work.cancel()
            (ring, computeSession) = (nil, nil)
        }
        publishStatus()
    }

    private func settle(isMemoryShort: Bool) { (Task.isCancelled ? nil : retention.settled(isMemoryShort: isMemoryShort)).map(enter) }

    private func releaseDrawables() {
        detach()
        metalLayer.take()?.removeFromSuperlayer()
        (drawableSize, drawnSize, layerCount) = (.zero, .zero, layerCount &+ 1)
        _ = lastPresentation.take().map { _ in events.yield(.cleared) }
    }

    // --- [PREPARATION]

    private func prepare(again: Bool) {
        let device = pipelines.isEmpty || ring?.made == nil ? nil : metalLayer?.device
        let wanted = device.map { device in (device: device, key: PreparationKey(device: device.registryID, format: shown.pixels.drawablePixelFormat, pipelines: pipelines)) }
        let isRepeated: Bool = again && preparation?.result?.failed != nil
        switch wanted {
        case nil: preparation.take()?.work.cancel()
        case let (_, key)? where preparation?.key == key && !isRepeated: ()
        case let (device, key)?:
            preparation?.work.cancel()
            let work = Task<Void, Never> { [weak self] in
                let result = await Result { () async throws(RenderingError) in try await EffectLibrary.prepare(key.pipelines, device: device, format: key.format) }
                self?.take(result, for: key)
            }
            preparation = (key: key, work: work, result: nil)
        }
    }

    private func take(_ result: Result<Renderer, RenderingError>, for key: PreparationKey) {
        let isWanted = !Task.isCancelled && preparation?.key == key
        preparation?.result = isWanted ? result : preparation?.result
        (isWanted ? self : nil)?.reconcile()
    }

    // --- [EVENTS]

    private func receive(_ event: SurfaceEvent<State>) {
        switch event {
        case .status(let next): (next == status ? onStatusChange : nil)?(next)
        case .cleared: (lastPresentation == nil ? onPresentation : nil)?(nil)
        case .changed where !renderer.isRecovering && ring?.made?.needsReplacement == true: replaceLostRing()
        case .changed: publishStatus()
        case .presented(let shown, let drawable, let attempt, let drawn, let layer) where layer == layerCount:
            let moment = shown.presented.flatMap { moment in moment > 0 && moment.isFinite ? moment : nil }
            onPresentation?(SurfacePresentation(state: shown.state, time: shown.time, target: shown.target, presented: moment, gpu: attempt.gpuDuration))
            let order = moment.map { moment in (moment, drawable) }
            let isNewest = order.map { order in lastPresentation.map { last in last < order } ?? true } ?? false
            let isDropped = order == nil && !renderer.retry(attempt)
            lastPresentation = isNewest ? order : lastPresentation
            (isNewest || isDropped ? renderer.lead(of: attempt, drawnBeside: isNewest ? drawn : nil) : nil)?.present()
        case .presented: ()
        }
    }

    private func publishStatus() {
        let failure = lastPipelineError
        let isPreparing: Bool = !pipelines.isEmpty && preparation != nil && preparation?.result == nil
        let current: MetalSurfaceStatus =
            switch (ring?.made, failure) {
            case (nil, let error?): .unavailable(error)
            case (.some, let error?): .faulted(error)
            case (_, nil) where isPreparing: .preparing
            case (.some, nil): canSubmit ? capabilities.map { shown in MetalSurfaceStatus.active(shown) } ?? .idle : .paused
            case (nil, nil): .idle
            }
        let next = renderer.isRecovering ? status : current
        _ = (next == status ? nil : events)?.yield(.status(next))
        status = next
        (failure != nil || !renderer.awaitsFrame ? lead : nil)?.present()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Result {
    fileprivate var made: Success? {
        switch self {
        case .success(let value): value
        case .failure: nil
        }
    }

    fileprivate var failed: Failure? {
        switch self {
        case .success: nil
        case .failure(let error): error
        }
    }
}

extension CAMetalLayer {
    fileprivate func show(_ settings: MetalSurfaceConfiguration, on device: any MTLDevice, headroom: CGFloat) {
        let (metadata, range) = (settings.toneMapping.metadata, settings.dynamicRangePreference ?? .standard)
        self.device = device
        (name, pixelFormat, colorspace) = (settings.label, settings.pixels.drawablePixelFormat, settings.pixels.drawableColorSpace.cgColorSpace)
        wantsExtendedDynamicRangeContent = metadata != nil || range != .standard
        (edrMetadata, preferredDynamicRange, contentsHeadroom) = (metadata, range, metadata == nil ? headroom : 0)
        toneMapMode = metadata != nil || range == .standard ? .automatic : .ifSupported
        (presentsWithTransaction, framebufferOnly) = (settings.presentsWithTransaction, settings.drawableAccess == .renderAttachment)
        (maximumDrawableCount, contentsGravity, isOpaque) = (settings.ringDepth.rawValue, settings.contentsGravity, settings.isOpaque)
    }

    fileprivate func place(in bounds: CGRect, at scale: CGFloat, holding pixels: CGSize) { (frame, contentsScale, drawableSize) = (bounds, scale, pixels) }
}
