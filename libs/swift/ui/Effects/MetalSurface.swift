internal import Appearance
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Foundation
@unsafe @preconcurrency public import Metal
public import MetalPipeline
public import Motion
@unsafe @preconcurrency public import QuartzCore
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalSurfaceRenderThread: Sendable {
    public static let defaultStackSize = 8 * 1024 * 1024
    public static let minimumStackSize = 512 * 1024
}

public struct EmptySurfaceState: Equatable, Hashable, Sendable {
    public init() {}
}

public enum MetalSurfaceScheduling<State: Equatable & Sendable>: Sendable {
    case mainDisplayLink(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void)
    case onDemand(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void)
    case dedicatedThread(
        stackSize: Int = MetalSurfaceRenderThread.defaultStackSize,
        state: State,
        encoder: @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
    )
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

    public init(
        frameBudgetSeconds: TimeInterval = 0.008,
        tripConsecutiveOverruns: Int = 3,
        cooldownFrames: Int = 30,
    ) {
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
            case .closed, .halfOpen:
                return true
            case .open(let remaining):
                phase = remaining <= 1 ? .halfOpen : .open(remainingSkips: remaining - 1)
                return false
        }
    }

    public mutating func recordCommitDuration(_ duration: TimeInterval) {
        guard duration.isFinite, duration >= 0 else { return }
        let isOverrun = duration > frameBudgetSeconds
        let nextOverruns = isOverrun ? consecutiveOverruns + 1 : 0
        totalOverruns += isOverrun ? 1 : 0
        consecutiveOverruns = nextOverruns
        phase =
            switch (isOverrun, phase, nextOverruns >= tripConsecutiveOverruns) {
                case (true, .halfOpen, _), (true, _, true): .open(remainingSkips: cooldownFrames)
                case (true, _, false): phase
                case (false, _, _): .closed
            }
    }

    public mutating func reset() {
        consecutiveOverruns = 0
        phase = .closed
    }
}

public enum MetalSurfaceColorSpace: Hashable, CaseIterable, Sendable {
    case extendedLinearDisplayP3
    case displayP3
    case extendedSRGB
    case sRGB

    public var cgColorSpace: CGColorSpace? {
        switch self {
            case .extendedLinearDisplayP3: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            case .displayP3: CGColorSpace(name: CGColorSpace.displayP3)
            case .extendedSRGB: CGColorSpace(name: CGColorSpace.extendedSRGB)
            case .sRGB: CGColorSpace(name: CGColorSpace.sRGB)
        }
    }
}

public struct MetalSurfaceConfiguration: Equatable, Sendable {
    public var pixelFormat: MTLPixelFormat
    public var colorSpace: MetalSurfaceColorSpace
    public var wantsExtendedDynamicRangeContent: Bool
    public var preferredMinimumFrameRate: Float
    public var preferredMaximumFrameRate: Float
    public var preferredFrameRate: Float
    public var presentsWithTransaction: Bool
    public var ringDepth: RingDepth
    public var presentation: DrawablePresentation
    public var frameBudgetSeconds: TimeInterval

    public init(
        pixelFormat: MTLPixelFormat = .rgba16Float,
        colorSpace: MetalSurfaceColorSpace = .extendedLinearDisplayP3,
        wantsExtendedDynamicRangeContent: Bool = true,
        preferredMinimumFrameRate: Float = 80,
        preferredMaximumFrameRate: Float = 120,
        preferredFrameRate: Float = 120,
        presentsWithTransaction: Bool = false,
        ringDepth: RingDepth = .triple,
        presentation: DrawablePresentation = .immediate,
        frameBudgetSeconds: TimeInterval = 0.008,
    ) {
        self.pixelFormat = pixelFormat
        self.colorSpace = colorSpace
        self.wantsExtendedDynamicRangeContent = wantsExtendedDynamicRangeContent
        self.preferredMinimumFrameRate = preferredMinimumFrameRate
        self.preferredMaximumFrameRate = preferredMaximumFrameRate
        self.preferredFrameRate = preferredFrameRate
        self.presentsWithTransaction = presentsWithTransaction
        self.ringDepth = ringDepth
        self.presentation = presentation
        self.frameBudgetSeconds = frameBudgetSeconds
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pixelFormat == rhs.pixelFormat
            && lhs.colorSpace == rhs.colorSpace
            && lhs.wantsExtendedDynamicRangeContent == rhs.wantsExtendedDynamicRangeContent
            && lhs.preferredMinimumFrameRate == rhs.preferredMinimumFrameRate
            && lhs.preferredMaximumFrameRate == rhs.preferredMaximumFrameRate
            && lhs.preferredFrameRate == rhs.preferredFrameRate
            && lhs.presentsWithTransaction == rhs.presentsWithTransaction
            && lhs.ringDepth == rhs.ringDepth
            && presentationEquals(lhs.presentation, rhs.presentation)
            && lhs.frameBudgetSeconds == rhs.frameBudgetSeconds
    }

    private static func presentationEquals(_ lhs: DrawablePresentation, _ rhs: DrawablePresentation) -> Bool {
        switch (lhs, rhs) {
            case (.immediate, .immediate), (.manual, .manual): true
            case (.afterMinimumDuration(let a), .afterMinimumDuration(let b)): a == b
            default: false
        }
    }

    var frameRateRange: CAFrameRateRange {
        CAFrameRateRange(minimum: preferredMinimumFrameRate, maximum: preferredMaximumFrameRate, preferred: preferredFrameRate)
    }

    func resolvedFrameRateRange(renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        switch (renderActivity, budget) {
            case (.paused, _), (_, .paused), (_, .reduced), (_, .minimal):
                CAFrameRateRange(minimum: 0, maximum: 0, preferred: 0)
            case (.throttled(let hz), _):
                CAFrameRateRange(minimum: Float(max(1, min(hz, 60))), maximum: Float(max(1, hz)), preferred: Float(max(1, hz)))
            case (.active, .balanced):
                CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            case (.active, .full):
                frameRateRange
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct BackgroundRenderSnapshot<State: Equatable & Sendable>: Sendable {
    var state: State
    var context: EffectContext
    var budget: EffectBudget
    var renderActivity: RenderActivity
    var configuration: MetalSurfaceConfiguration
    var isAttachedToWindow: Bool
    var encoder: @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void
}

private final class BackgroundRenderDelegate<State: Equatable & Sendable>: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    let frameRing: FrameRing
    let snapshot: Mutex<BackgroundRenderSnapshot<State>>
    private let circuitBreaker: Mutex<GPUCircuitBreaker>

    init(snapshot: BackgroundRenderSnapshot<State>, frameRing: FrameRing) {
        self.frameRing = frameRing
        self.snapshot = Mutex(snapshot)
        self.circuitBreaker = Mutex(GPUCircuitBreaker(frameBudgetSeconds: snapshot.configuration.frameBudgetSeconds))
        super.init()
    }

    func updateBudget(_ seconds: TimeInterval) {
        circuitBreaker.withLock { breaker in
            breaker = GPUCircuitBreaker(frameBudgetSeconds: seconds)
        }
    }

    func metalDisplayLink(_: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let active = snapshot.withLock { current in current }
        guard active.isAttachedToWindow,
            !active.renderActivity.isPaused,
            active.budget.permitsShaders,
            !active.budget.isPaused,
            circuitBreaker.withLock({ breaker in breaker.shouldAttemptFrame() })
        else { return }
        let frameBudget = active.configuration.frameBudgetSeconds
        do throws(MetalPipelineError) {
            guard let slot = try frameRing.tryAcquireSlot() else { return }
            let drawable = update.drawable
            let drawableSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            let liveContext = active.context.withTime(update.targetTimestamp)
            let submissionID = try frameRing.submit(
                slot,
                drawable: drawable,
                presentation: active.configuration.presentation,
                label: "Effects.MetalSurface.Dedicated",
            ) { graph throws(MetalPipelineError) in
                try active.encoder(&graph, drawable, drawableSize, update.targetTimestamp, active.state, liveContext, active.budget)
            }
            Task { [weak self] in
                guard let self else { return }
                do throws(MetalPipelineError) {
                    let metrics = try await frameRing.awaitCompletion(submissionID)
                    let elapsed = max(0, metrics.gpuEndTime - metrics.gpuStartTime)
                    circuitBreaker.withLock { breaker in breaker.recordCommitDuration(elapsed) }
                } catch {
                    if error.reason != .cancelled {
                        circuitBreaker.withLock { breaker in breaker.recordCommitDuration(frameBudget + 1) }
                    }
                }
            }
        } catch {
            if error.reason != .cancelled {
                circuitBreaker.withLock { breaker in breaker.recordCommitDuration(frameBudget + 1) }
            }
        }
    }
}

private final class DedicatedDisplayLinkRunner: Thread {
    private struct LoopState: Sendable {
        var runLoop: CFRunLoop?
        var wakeSource: CFRunLoopSource?
        var shouldStop = false
        var isPaused = true
        var frameRateRange: CAFrameRateRange?
    }

    private let state = Mutex(LoopState())
    private let displayLink: CAMetalDisplayLink

    init(stackSize: Int, displayLink: CAMetalDisplayLink) {
        self.displayLink = displayLink
        super.init()
        self.name = "Effects.MetalSurface.RenderThread"
        self.qualityOfService = .userInteractive
        self.stackSize = max(MetalSurfaceRenderThread.minimumStackSize, stackSize)
        self.start()
    }

    deinit {
        stop()
    }

    func update(isActive: Bool, frameRateRange: CAFrameRateRange?) {
        let wakeup = state.withLock { current -> (CFRunLoop, CFRunLoopSource)? in
            current.isPaused = !isActive
            current.frameRateRange = frameRateRange
            guard !current.shouldStop, let runLoop = current.runLoop, let source = current.wakeSource else { return nil }
            return (runLoop, source)
        }
        if let (cfRunLoop, source) = wakeup {
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(cfRunLoop)
        }
    }

    func stop() {
        let wakeup = state.withLock { current -> (CFRunLoop, CFRunLoopSource)? in
            current.shouldStop = true
            current.isPaused = true
            guard let runLoop = current.runLoop, let source = current.wakeSource else { return nil }
            return (runLoop, source)
        }
        if let (cfRunLoop, source) = wakeup {
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(cfRunLoop)
        }
    }

    override func main() {
        let keepAlive = Port()
        let currentRunLoop = RunLoop.current
        let currentCF = CFRunLoopGetCurrent()
        currentRunLoop.add(keepAlive, forMode: .common)

        var sourceContext = unsafe CFRunLoopSourceContext()
        unsafe sourceContext.perform = { _ in CFRunLoopStop(CFRunLoopGetCurrent()) }
        let wakeSource = unsafe CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext)
        if let wakeSource {
            CFRunLoopAddSource(currentCF, wakeSource, CFRunLoopMode.commonModes)
        }

        displayLink.add(to: currentRunLoop, forMode: .common)

        state.withLock { current in
            current.runLoop = currentCF
            current.wakeSource = wakeSource
        }

        defer {
            displayLink.isPaused = true
            displayLink.invalidate()
            if let wakeSource {
                CFRunLoopRemoveSource(currentCF, wakeSource, CFRunLoopMode.commonModes)
                CFRunLoopSourceInvalidate(wakeSource)
            }
            currentRunLoop.remove(keepAlive, forMode: .common)
            state.withLock { current in
                current.runLoop = nil
                current.wakeSource = nil
            }
        }

        while !state.withLock(\.shouldStop) {
            applyDisplayLinkState()
            if !state.withLock(\.shouldStop) {
                CFRunLoopRun()
            }
        }
    }

    private func applyDisplayLinkState() {
        let (isPaused, frameRateRange, shouldStop) = state.withLock { current in
            (current.isPaused, current.frameRateRange, current.shouldStop)
        }
        displayLink.isPaused = shouldStop || isPaused
        if let frameRateRange {
            displayLink.preferredFrameRateRange = frameRateRange
        }
    }
}

@MainActor
public final class MetalSurfaceView<State: Equatable & Sendable>: NSView, CAMetalDisplayLinkDelegate {
    // --- [STATE]

    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var renderActivity: RenderActivity
    private var scheduling: MetalSurfaceScheduling<State>
    private var frameRing: FrameRing?
    private var displayLink: CAMetalDisplayLink?
    private var backgroundHandler: BackgroundRenderDelegate<State>?
    private var dedicatedRunner: DedicatedDisplayLinkRunner?
    private var dedicatedStackSize: Int?
    private var circuitBreaker: GPUCircuitBreaker
    private var lastSubmittedSize: CGSize = .zero
    public private(set) var lastPipelineError: MetalPipelineError?

    // --- [INITIALIZATION]

    public init(
        scheduling: MetalSurfaceScheduling<State>,
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active,
    ) {
        self.configuration = configuration
        self.context = context
        self.budget = budget
        self.renderActivity = renderActivity
        self.scheduling = scheduling
        self.circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureLayer()
        configurePipeline()
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    isolated deinit {
        tearDown()
    }

    public override func makeBackingLayer() -> CALayer {
        CAMetalLayer()
    }

    public var metalLayer: CAMetalLayer? {
        layer as? CAMetalLayer
    }

    public var currentCircuitBreaker: GPUCircuitBreaker {
        circuitBreaker
    }

    // --- [LIFECYCLE]

    public func update(
        configuration: MetalSurfaceConfiguration,
        context: EffectContext,
        budget: EffectBudget,
        renderActivity: RenderActivity,
        scheduling: MetalSurfaceScheduling<State>,
    ) {
        let needsLayerUpdate = self.configuration != configuration
        let ringDepthChanged = self.configuration.ringDepth != configuration.ringDepth
        let budgetChanged = self.configuration.frameBudgetSeconds != configuration.frameBudgetSeconds
        let schedulingChanged =
            switch (self.scheduling, scheduling) {
                case (.mainDisplayLink, .mainDisplayLink), (.onDemand, .onDemand), (.dedicatedThread, .dedicatedThread): false
                case (.mainDisplayLink, .onDemand), (.mainDisplayLink, .dedicatedThread), (.onDemand, .mainDisplayLink),
                    (.onDemand, .dedicatedThread), (.dedicatedThread, .mainDisplayLink), (.dedicatedThread, .onDemand):
                    true
            }
        self.configuration = configuration
        self.context = context
        self.budget = budget
        self.renderActivity = renderActivity
        self.scheduling = scheduling

        if budgetChanged {
            circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
            backgroundHandler?.updateBudget(configuration.frameBudgetSeconds)
        }
        if ringDepthChanged || schedulingChanged {
            stopScheduling()
            if ringDepthChanged {
                detachRing()
                configurePipeline()
            }
        }
        if needsLayerUpdate || schedulingChanged {
            configureLayer()
        }
        syncScheduling()
    }

    public func requestRedraw() {
        guard case .onDemand(let encoder) = scheduling,
            isAttachedToWindow,
            let metalLayer,
            metalLayer.drawableSize.width > 0,
            metalLayer.drawableSize.height > 0,
            let drawable = metalLayer.nextDrawable()
        else { return }
        renderMainFrame(drawable: drawable, targetTimestamp: CACurrentMediaTime(), encoder: encoder)
    }

    public func tearDown() {
        stopScheduling()
        detachRing()
    }

    public override func layout() {
        super.layout()
        updateDrawableSize()
        if case .onDemand = scheduling {
            requestRedraw()
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stopScheduling()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isAttachedToWindow {
            updateDrawableSize()
            syncScheduling()
        } else {
            stopScheduling()
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        stopScheduling()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        if isAttachedToWindow {
            updateDrawableSize()
            syncScheduling()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        if case .onDemand = scheduling {
            requestRedraw()
        }
    }

    public func metalDisplayLink(_: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard case .mainDisplayLink(let encoder) = scheduling else { return }
        renderMainFrame(drawable: update.drawable, targetTimestamp: update.targetTimestamp, encoder: encoder)
    }

    // --- [RENDERING]

    private var isAttachedToWindow: Bool {
        !isHiddenOrHasHiddenAncestor && (unsafe window != nil)
    }

    private func configureLayer() {
        guard let metalLayer else { return }
        metalLayer.device = metalLayer.device ?? MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = configuration.pixelFormat
        metalLayer.colorspace = configuration.colorSpace.cgColorSpace
        metalLayer.wantsExtendedDynamicRangeContent = configuration.wantsExtendedDynamicRangeContent
        metalLayer.presentsWithTransaction =
            switch scheduling {
                case .dedicatedThread: false
                case .mainDisplayLink, .onDemand: configuration.presentsWithTransaction
            }
        metalLayer.framebufferOnly = false
        updateDrawableSize()
    }

    private func configurePipeline() {
        guard let metalLayer, let device = metalLayer.device ?? MTLCreateSystemDefaultDevice() else { return }
        metalLayer.device = device
        do throws(MetalPipelineError) {
            let ring = try FrameRing(device: device, depth: configuration.ringDepth, label: "Effects.MetalSurface")
            try ring.residency.attachLayer(metalLayer, to: ring.commandQueue, owner: self, evictable: false)
            self.frameRing = ring
            self.lastPipelineError = nil
        } catch {
            self.lastPipelineError = error
        }
    }

    private func detachRing() {
        if let metalLayer, let frameRing {
            frameRing.residency.detachLayer(metalLayer, from: frameRing.commandQueue)
        }
        frameRing = nil
    }

    private func updateDrawableSize() {
        guard let metalLayer else { return }
        let scale = unsafe window?.backingScaleFactor ?? 2.0
        guard bounds.width.isFinite, bounds.height.isFinite, scale.isFinite, scale > 0 else { return }
        metalLayer.contentsScale = scale
        let pixelSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if lastSubmittedSize != pixelSize {
            metalLayer.drawableSize = pixelSize
            lastSubmittedSize = pixelSize
        }
    }

    private func syncScheduling() {
        let active = isAttachedToWindow && !renderActivity.isPaused && budget.permitsShaders && !budget.isPaused
        let targetRange = configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        switch scheduling {
            case .mainDisplayLink:
                stopDedicatedRunner()
                guard active else {
                    stopMainDisplayLink()
                    return
                }
                if let displayLink {
                    displayLink.preferredFrameRateRange = targetRange
                    displayLink.isPaused = false
                } else if let metalLayer {
                    let link = CAMetalDisplayLink(metalLayer: metalLayer)
                    link.delegate = self
                    link.preferredFrameRateRange = targetRange
                    link.add(to: .main, forMode: .common)
                    displayLink = link
                }
            case .onDemand:
                stopMainDisplayLink()
                stopDedicatedRunner()
                if isAttachedToWindow, budget.permitsShaders {
                    requestRedraw()
                }
            case .dedicatedThread(let stackSize, let state, let encoder):
                stopMainDisplayLink()
                syncDedicatedRunner(stackSize: stackSize, state: state, encoder: encoder, isActive: active, frameRateRange: targetRange)
        }
    }

    private func syncDedicatedRunner(
        stackSize: Int,
        state: State,
        encoder: @escaping @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
        isActive: Bool,
        frameRateRange: CAFrameRateRange,
    ) {
        guard let metalLayer, let frameRing else { return }
        let snapshot = BackgroundRenderSnapshot(
            state: state,
            context: context,
            budget: budget,
            renderActivity: renderActivity,
            configuration: configuration,
            isAttachedToWindow: isAttachedToWindow,
            encoder: encoder,
        )
        if let existingHandler = backgroundHandler, dedicatedStackSize == stackSize, let runner = dedicatedRunner {
            existingHandler.snapshot.withLock { held in held = snapshot }
            runner.update(isActive: isActive, frameRateRange: isActive ? frameRateRange : nil)
            return
        }
        stopDedicatedRunner()
        let handler = BackgroundRenderDelegate(snapshot: snapshot, frameRing: frameRing)
        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = handler
        let runner = DedicatedDisplayLinkRunner(stackSize: stackSize, displayLink: link)
        backgroundHandler = handler
        dedicatedRunner = runner
        dedicatedStackSize = stackSize
        runner.update(isActive: isActive, frameRateRange: isActive ? frameRateRange : nil)
    }

    private func stopScheduling() {
        stopMainDisplayLink()
        stopDedicatedRunner()
    }

    private func stopMainDisplayLink() {
        displayLink?.isPaused = true
        displayLink?.invalidate()
        displayLink = nil
    }

    private func stopDedicatedRunner() {
        dedicatedRunner?.stop()
        dedicatedRunner = nil
        backgroundHandler = nil
        dedicatedStackSize = nil
    }

    private func renderMainFrame(
        drawable: any CAMetalDrawable,
        targetTimestamp: CFTimeInterval,
        encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
    ) {
        guard isAttachedToWindow, budget.permitsShaders else { return }
        if case .mainDisplayLink = scheduling, renderActivity.isPaused || budget.isPaused { return }
        guard circuitBreaker.shouldAttemptFrame(), let frameRing else { return }
        let frameBudget = configuration.frameBudgetSeconds
        let drawableSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let liveContext = context.withTime(targetTimestamp)
        let activeBudget = budget
        do throws(MetalPipelineError) {
            guard let slot = try frameRing.tryAcquireSlot() else { return }
            let submissionID = try frameRing.submit(
                slot,
                drawable: drawable,
                presentation: configuration.presentation,
                label: "Effects.MetalSurface",
            ) { graph throws(MetalPipelineError) in
                try encoder(&graph, drawable, drawableSize, targetTimestamp, liveContext, activeBudget)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do throws(MetalPipelineError) {
                    let metrics = try await frameRing.awaitCompletion(submissionID)
                    circuitBreaker.recordCommitDuration(max(0, metrics.gpuEndTime - metrics.gpuStartTime))
                } catch {
                    if error.reason != .cancelled {
                        lastPipelineError = error
                        circuitBreaker.recordCommitDuration(frameBudget + 1)
                    }
                }
            }
        } catch {
            if error.reason != .cancelled {
                lastPipelineError = error
                circuitBreaker.recordCommitDuration(frameBudget + 1)
            }
        }
    }
}

extension MetalSurfaceView where State == EmptySurfaceState {
    public convenience init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
    ) {
        self.init(
            scheduling: .mainDisplayLink(encoder: encoder),
            configuration: configuration,
            context: context,
            budget: budget,
            renderActivity: renderActivity,
        )
    }

    public func update(
        configuration: MetalSurfaceConfiguration,
        context: EffectContext,
        budget: EffectBudget,
        renderActivity: RenderActivity,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
    ) {
        update(
            configuration: configuration,
            context: context,
            budget: budget,
            renderActivity: renderActivity,
            scheduling: .mainDisplayLink(encoder: encoder),
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalSurface<State: Equatable & Sendable>: NSViewRepresentable {
    private let configuration: MetalSurfaceConfiguration
    private let scheduling: MetalSurfaceScheduling<State>

    public init(
        scheduling: MetalSurfaceScheduling<State>,
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
    ) {
        self.configuration = configuration
        self.scheduling = scheduling
    }

    public func makeNSView(context: Context) -> MetalSurfaceView<State> {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, time: CACurrentMediaTime())
        let budget = EffectBudget.resolve(renderActivity: environment.renderActivity, motionPolicy: environment.motionPolicy)
        return MetalSurfaceView(
            scheduling: scheduling,
            configuration: configuration,
            context: effectContext,
            budget: budget,
            renderActivity: environment.renderActivity,
        )
    }

    public func updateNSView(_ nsView: MetalSurfaceView<State>, context: Context) {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, time: CACurrentMediaTime())
        let budget = EffectBudget.resolve(renderActivity: environment.renderActivity, motionPolicy: environment.motionPolicy)
        nsView.update(
            configuration: configuration,
            context: effectContext,
            budget: budget,
            renderActivity: environment.renderActivity,
            scheduling: scheduling,
        )
    }

    public static func dismantleNSView(_ nsView: MetalSurfaceView<State>, coordinator _: ()) {
        nsView.tearDown()
    }
}

extension MetalSurface where State == EmptySurfaceState {
    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
    ) {
        self.init(scheduling: .mainDisplayLink(encoder: encoder), configuration: configuration)
    }
}
