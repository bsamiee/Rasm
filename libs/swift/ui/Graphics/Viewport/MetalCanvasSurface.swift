internal import Appearance
internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
public import Effects
internal import Foundation
public import MetalPipeline
internal import Motion
@unsafe @preconcurrency public import QuartzCore
public import SwiftUI
internal import Synchronization
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public typealias MetalCanvasSurfaceEncoder =
    @Sendable (
        inout PassGraph,
        any CAMetalDrawable,
        CGSize,
        CFTimeInterval,
        PresentedViewport,
        EffectContext,
        EffectBudget,
    ) throws(MetalPipelineError) -> Void

public enum MetalCanvasRenderMode: Equatable, Hashable, Sendable {
    public static let defaultRenderThreadStackSize = 8 * 1024 * 1024
    public static let minimumRenderThreadStackSize = 512 * 1024

    case synchronizedWithOverlays
    case dedicatedRenderThread(stackSize: Int = defaultRenderThreadStackSize)
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct DedicatedRenderSnapshot: Sendable {
    var viewport: PresentedViewport
    var context: EffectContext
    var budget: EffectBudget
    var renderActivity: RenderActivity
    var configuration: MetalSurfaceConfiguration
    var isAttachedToWindow: Bool
    var encoder: MetalCanvasSurfaceEncoder
}

private final class DedicatedMetalRenderDelegate: NSObject, CAMetalDisplayLinkDelegate, Sendable {
    let frameRing: FrameRing
    let snapshot: Mutex<DedicatedRenderSnapshot>
    private let circuitBreaker: Mutex<GPUCircuitBreaker>

    init?(snapshot: DedicatedRenderSnapshot, device: any MTLDevice) {
        let ringResult = Result { () throws(MetalPipelineError) in
            try FrameRing(device: device, depth: snapshot.configuration.ringDepth, label: "Graphics.MetalCanvasSurface")
        }
        guard case .success(let ring) = ringResult else {
            return nil
        }
        self.frameRing = ring
        self.snapshot = Mutex(snapshot)
        self.circuitBreaker = Mutex(GPUCircuitBreaker(frameBudgetSeconds: snapshot.configuration.frameBudgetSeconds))
        super.init()
    }

    func metalDisplayLink(_: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let activeSnapshot = snapshot.withLock { current in current }
        guard activeSnapshot.isAttachedToWindow,
            !activeSnapshot.renderActivity.isPaused,
            activeSnapshot.budget.permitsShaders,
            circuitBreaker.withLock({ breaker in breaker.shouldAttemptFrame() })
        else { return }
        let frameBudget = activeSnapshot.configuration.frameBudgetSeconds
        do throws(MetalPipelineError) {
            guard let slot = try frameRing.tryAcquireSlot() else { return }
            let drawable = update.drawable
            let drawableSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            let encoder = activeSnapshot.encoder
            let viewport = activeSnapshot.viewport
            let context = activeSnapshot.context
            let budget = activeSnapshot.budget

            let submissionID = try frameRing.submit(
                slot,
                drawable: drawable,
                presentation: activeSnapshot.configuration.presentation,
                label: "Graphics.MetalCanvasSurface",
            ) { graph throws(MetalPipelineError) in
                try encoder(&graph, drawable, drawableSize, update.targetTimestamp, viewport, context, budget)
            }

            Task { [weak self] in
                guard let self else { return }
                let outcome = await Result { () async throws(MetalPipelineError) in
                    try await frameRing.awaitCompletion(submissionID)
                }
                switch outcome {
                    case .success(let metrics):
                        let elapsed = max(0, metrics.gpuEndTime - metrics.gpuStartTime)
                        circuitBreaker.withLock { breaker in
                            breaker.recordCommitDuration(elapsed)
                        }
                    case .failure(let error) where error.reason != .cancelled:
                        circuitBreaker.withLock { breaker in
                            breaker.recordCommitDuration(frameBudget + 1)
                        }
                    case .failure:
                        break
                }
            }
        } catch {
            if error.reason != .cancelled {
                circuitBreaker.withLock { breaker in
                    breaker.recordCommitDuration(frameBudget + 1)
                }
            }
        }
    }
}

private final class DedicatedRunLoopCoordinator: Sendable {
    private struct LoopState: Sendable {
        var runLoop: CFRunLoop?
        var shouldStop = false
        var isPaused = true
        var frameRateRange: CAFrameRateRange?
    }

    private final class Runtime: Sendable {
        let state = Mutex(LoopState())
        let linkSlot: Mutex<CAMetalDisplayLink?>
        let ready = DispatchGroup()
        let exited = DispatchGroup()

        init(displayLink link: consuming sending CAMetalDisplayLink) {
            self.linkSlot = Mutex(link)
        }

        func run() {
            let keepAlive = Port()
            let currentRunLoop = RunLoop.current
            let currentCF = CFRunLoopGetCurrent()
            currentRunLoop.add(keepAlive, forMode: .common)

            let ownedLink = linkSlot.withLock { slot in slot }
            ownedLink?.add(to: currentRunLoop, forMode: .common)
            applyDisplayLinkState()

            let alreadyStopped = state.withLock { current in
                current.runLoop = currentCF
                return current.shouldStop
            }
            ready.leave()

            defer {
                ownedLink?.isPaused = true
                ownedLink?.invalidate()
                linkSlot.withLock { slot in slot = nil }
                currentRunLoop.remove(keepAlive, forMode: .common)
                state.withLock { current in
                    current.runLoop = nil
                }
                exited.leave()
            }

            if !alreadyStopped {
                while !state.withLock({ current in current.shouldStop }) {
                    CFRunLoopRun()
                }
            }
        }

        func applyDisplayLinkState() {
            let (isPaused, frameRateRange, shouldStop) = state.withLock { current in
                (current.isPaused, current.frameRateRange, current.shouldStop)
            }
            linkSlot.withLock { link in
                guard let link else { return }
                link.isPaused = shouldStop || isPaused
                if let frameRateRange {
                    link.preferredFrameRateRange = frameRateRange
                }
            }
        }

        func stop() {
            let cfRunLoop = state.withLock { current -> CFRunLoop? in
                current.shouldStop = true
                current.isPaused = true
                return current.runLoop
            }
            if let cfRunLoop {
                CFRunLoopPerformBlock(cfRunLoop, CFRunLoopMode.commonModes.rawValue) {
                    CFRunLoopStop(cfRunLoop)
                }
                CFRunLoopWakeUp(cfRunLoop)
                if CFRunLoopGetCurrent() !== cfRunLoop {
                    exited.wait()
                }
            }
        }
    }

    private let runtime: Runtime

    init(stackSize: Int, displayLink link: consuming sending CAMetalDisplayLink) {
        let runtime = Runtime(displayLink: link)
        self.runtime = runtime
        runtime.ready.enter()
        runtime.exited.enter()
        let clampedStack = max(MetalCanvasRenderMode.minimumRenderThreadStackSize, stackSize)
        let thread = Thread {
            runtime.run()
        }
        thread.name = "Graphics.MetalCanvasSurface.RenderThread"
        thread.qualityOfService = .userInteractive
        thread.stackSize = clampedStack
        thread.start()
        runtime.ready.wait()
    }

    deinit {
        runtime.stop()
    }

    func updateDisplayLink(isActive: Bool, frameRateRange: CAFrameRateRange?) {
        let cfRunLoop = runtime.state.withLock { current -> CFRunLoop? in
            current.isPaused = !isActive
            current.frameRateRange = frameRateRange
            return current.shouldStop ? nil : current.runLoop
        }
        guard let cfRunLoop else { return }
        let runtime = self.runtime
        CFRunLoopPerformBlock(cfRunLoop, CFRunLoopMode.commonModes.rawValue) {
            runtime.applyDisplayLinkState()
        }
        CFRunLoopWakeUp(cfRunLoop)
    }

    func stop() {
        runtime.stop()
    }
}

@MainActor
private final class DedicatedMetalCanvasView: NSView {
    private var snapshot: DedicatedRenderSnapshot
    private var linkHandler: DedicatedMetalRenderDelegate?
    private var coordinator: DedicatedRunLoopCoordinator?
    private var lastDrawableSize: CGSize = .zero

    init(snapshot: DedicatedRenderSnapshot, stackSize: Int) {
        self.snapshot = snapshot
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureLayer(snapshot.configuration)
        if let metalLayer = layer as? CAMetalLayer,
            let device = metalLayer.device ?? MTLCreateSystemDefaultDevice()
        {
            metalLayer.device = device
            if let handler = DedicatedMetalRenderDelegate(snapshot: snapshot, device: device) {
                do throws(MetalPipelineError) {
                    try handler.frameRing.residency.attachLayer(metalLayer, to: handler.frameRing.commandQueue, owner: self, evictable: false)
                } catch {
                    return
                }
                self.linkHandler = handler
                let link = CAMetalDisplayLink(metalLayer: metalLayer)
                link.delegate = handler
                self.coordinator = DedicatedRunLoopCoordinator(stackSize: stackSize, displayLink: link)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    isolated deinit {
        tearDown()
    }

    override func makeBackingLayer() -> CALayer {
        CAMetalLayer()
    }

    func update(with next: DedicatedRenderSnapshot) {
        var resolved = next
        resolved.isAttachedToWindow = !isHiddenOrHasHiddenAncestor && (unsafe window != nil)
        let needsLayerUpdate = snapshot.configuration != resolved.configuration
        snapshot = resolved
        linkHandler?.snapshot.withLock { current in current = resolved }
        if needsLayerUpdate {
            configureLayer(resolved.configuration)
        }
        syncDisplayLink()
    }

    func tearDown() {
        coordinator?.stop()
        coordinator = nil
        if let metalLayer = layer as? CAMetalLayer, let linkHandler {
            linkHandler.frameRing.residency.detachLayer(metalLayer, from: linkHandler.frameRing.commandQueue)
        }
        linkHandler = nil
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            updateWindowAttachment(false)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateWindowAttachment(!isHiddenOrHasHiddenAncestor && (unsafe window != nil))
        updateDrawableSize()
        syncDisplayLink()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateWindowAttachment(false)
        syncDisplayLink()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateWindowAttachment(!isHiddenOrHasHiddenAncestor && (unsafe window != nil))
        syncDisplayLink()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateWindowAttachment(_ attached: Bool) {
        var resolved = snapshot
        resolved.isAttachedToWindow = attached
        snapshot = resolved
        linkHandler?.snapshot.withLock { current in current = resolved }
    }

    private func configureLayer(_ configuration: MetalSurfaceConfiguration) {
        guard let metalLayer = layer as? CAMetalLayer else { return }
        metalLayer.device = metalLayer.device ?? MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = configuration.pixelFormat
        metalLayer.colorspace = configuration.colorSpace.cgColorSpace
        metalLayer.wantsExtendedDynamicRangeContent = configuration.wantsExtendedDynamicRangeContent
        metalLayer.presentsWithTransaction = false
        metalLayer.framebufferOnly = false
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        guard let metalLayer = layer as? CAMetalLayer else { return }
        let scale = unsafe window?.backingScaleFactor ?? snapshot.viewport.backingScale
        guard bounds.width.isFinite, bounds.height.isFinite, scale.isFinite, scale > 0 else { return }
        metalLayer.contentsScale = scale
        let pixelSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if lastDrawableSize != pixelSize {
            metalLayer.drawableSize = pixelSize
            lastDrawableSize = pixelSize
        }
    }

    private func syncDisplayLink() {
        let isActive = snapshot.isAttachedToWindow && !snapshot.renderActivity.isPaused && snapshot.budget.permitsShaders && !snapshot.budget.isPaused
        let targetRange = isActive ? frameRateRange(for: snapshot) : nil
        coordinator?.updateDisplayLink(isActive: isActive, frameRateRange: targetRange)
    }

    private func frameRateRange(for current: DedicatedRenderSnapshot) -> CAFrameRateRange {
        switch (current.renderActivity, current.budget) {
            case (.paused, _), (_, .paused), (_, .reduced), (_, .minimal):
                CAFrameRateRange(minimum: 0, maximum: 0, preferred: 0)
            case (.throttled(let hz), _):
                CAFrameRateRange(minimum: Float(max(1, min(hz, 60))), maximum: Float(max(1, hz)), preferred: Float(max(1, hz)))
            case (.active, .balanced):
                CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            case (.active, .full):
                CAFrameRateRange(
                    minimum: current.configuration.preferredMinimumFrameRate,
                    maximum: current.configuration.preferredMaximumFrameRate,
                    preferred: current.configuration.preferredFrameRate,
                )
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalCanvasSurface<Overlay: View>: View {
    @Binding private var viewport: CanvasViewport
    private let mode: MetalCanvasRenderMode
    private let configuration: MetalSurfaceConfiguration
    private let isNavigationEnabled: Bool
    private let encoder: MetalCanvasSurfaceEncoder
    private let overlay: (CanvasViewport) -> Overlay

    public init(
        viewport: Binding<CanvasViewport>,
        mode: MetalCanvasRenderMode = .synchronizedWithOverlays,
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        isNavigationEnabled: Bool = true,
        encoder: @escaping MetalCanvasSurfaceEncoder,
        @ContentBuilder overlay: @escaping (CanvasViewport) -> Overlay = { _ in EmptyView() },
    ) {
        _viewport = viewport
        self.mode = mode
        self.configuration = configuration
        self.isNavigationEnabled = isNavigationEnabled
        self.encoder = encoder
        self.overlay = overlay
    }

    public var body: some View {
        InfiniteCanvas(
            viewport: $viewport,
            isNavigationEnabled: isNavigationEnabled,
            background: { currentViewport in
                metalLayerHost(for: currentViewport)
            },
            content: {
                overlay(viewport)
            },
        )
        .onWindowEvent(
            onWindowChange: { window in
                let scale = window?.backingScaleFactor ?? viewport.backingScale
                viewport.resize(to: viewport.viewportSize, backingScale: scale)
            },
            { event, state in
                switch event {
                    case .changedScreen, .changedBackingProperties, .screenParametersChanged:
                        viewport.resize(to: viewport.viewportSize, backingScale: state.backingScaleFactor)
                    default:
                        break
                }
            },
        )
    }

    @ViewBuilder
    private func metalLayerHost(for currentViewport: CanvasViewport) -> some View {
        let presented = currentViewport.presented
        switch mode {
            case .synchronizedWithOverlays:
                let syncedConfig = MetalSurfaceConfiguration(
                    pixelFormat: configuration.pixelFormat,
                    colorSpace: configuration.colorSpace,
                    wantsExtendedDynamicRangeContent: configuration.wantsExtendedDynamicRangeContent,
                    preferredMinimumFrameRate: configuration.preferredMinimumFrameRate,
                    preferredMaximumFrameRate: configuration.preferredMaximumFrameRate,
                    preferredFrameRate: configuration.preferredFrameRate,
                    presentsWithTransaction: true,
                    ringDepth: configuration.ringDepth,
                    presentation: configuration.presentation,
                    frameBudgetSeconds: configuration.frameBudgetSeconds,
                )
                MetalSurface(configuration: syncedConfig) { graph, drawable, size, timestamp, context, budget throws(MetalPipelineError) in
                    try encoder(&graph, drawable, size, timestamp, presented, context, budget)
                }
            case .dedicatedRenderThread(let stackSize):
                DedicatedMetalCanvasRepresentable(
                    viewport: presented,
                    configuration: configuration,
                    encoder: encoder,
                    stackSize: stackSize,
                )
        }
    }
}

private struct DedicatedMetalCanvasRepresentable: NSViewRepresentable {
    let viewport: PresentedViewport
    let configuration: MetalSurfaceConfiguration
    let encoder: MetalCanvasSurfaceEncoder
    let stackSize: Int

    func makeNSView(context: Context) -> DedicatedMetalCanvasView {
        DedicatedMetalCanvasView(snapshot: makeSnapshot(from: context.environment), stackSize: stackSize)
    }

    func updateNSView(_ view: DedicatedMetalCanvasView, context: Context) {
        view.update(with: makeSnapshot(from: context.environment))
    }

    static func dismantleNSView(_ view: DedicatedMetalCanvasView, coordinator _: ()) {
        view.tearDown()
    }

    private func makeSnapshot(from environment: EnvironmentValues) -> DedicatedRenderSnapshot {
        let effectContext = EffectContext(
            interaction: environment.surfaceInteractionChannel?.current ?? .idle,
            time: CACurrentMediaTime(),
            theme: EffectTheme(
                theme: environment.theme,
                colorScheme: environment.colorScheme,
                contrast: environment.colorSchemeContrast,
                pixelLength: environment.pixelLength,
            ),
            colorScheme: environment.colorScheme,
            contrast: environment.colorSchemeContrast,
            pixelLength: environment.pixelLength,
            reduceTransparency: environment.accessibilityReduceTransparency,
            isRTL: environment.layoutDirection == .rightToLeft,
        )
        let budget = EffectBudget.resolve(
            renderActivity: environment.renderActivity,
            motionPolicy: environment.motionPolicy,
        )
        return DedicatedRenderSnapshot(
            viewport: viewport,
            context: effectContext,
            budget: budget,
            renderActivity: environment.renderActivity,
            configuration: configuration,
            isAttachedToWindow: false,
            encoder: encoder,
        )
    }
}
