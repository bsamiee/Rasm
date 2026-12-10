public import AppKit
public import CoreGraphics
public import Effects
public import Foundation
public import MetalPipeline
public import Motion
public import QuartzCore
public import SwiftUI
internal import Synchronization
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public typealias MetalCanvasSurfaceEncoder = @Sendable (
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
        guard let ring = try? FrameRing(device: device, depth: snapshot.configuration.ringDepth, label: "Graphics.MetalCanvasSurface") else {
            return nil
        }
        self.frameRing = ring
        self.snapshot = Mutex(snapshot)
        self.circuitBreaker = Mutex(GPUCircuitBreaker(frameBudgetSeconds: snapshot.configuration.frameBudgetSeconds))
        super.init()
    }

    func metalDisplayLink(_: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let activeSnapshot = snapshot.withLock { current in current }
        let shouldAttempt = circuitBreaker.withLock { breaker in breaker.shouldAttemptFrame() }
        guard activeSnapshot.isAttachedToWindow,
            !activeSnapshot.renderActivity.isPaused,
            activeSnapshot.budget.permitsShaders,
            shouldAttempt
        else { return }
        let slotResult = Result { () throws(MetalPipelineError) in try frameRing.tryAcquireSlot() }
        guard case .success(let slot?) = slotResult else { return }

        let drawable = update.drawable
        let drawableSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let encoder = activeSnapshot.encoder
        let viewport = activeSnapshot.viewport
        let context = activeSnapshot.context
        let budget = activeSnapshot.budget

        let submission = Result { () throws(MetalPipelineError) in
            try frameRing.submit(
                slot,
                drawable: drawable,
                presentation: activeSnapshot.configuration.presentation,
                label: "Graphics.MetalCanvasSurface",
            ) { graph throws(MetalPipelineError) in
                try encoder(&graph, drawable, drawableSize, update.targetTimestamp, viewport, context, budget)
            }
        }
        guard case .success(let submissionID) = submission else { return }

        Task { [weak self] in
            do throws(MetalPipelineError) {
                guard let self else { return }
                let metrics = try await frameRing.awaitCompletion(submissionID)
                let elapsed = max(0, metrics.gpuEndTime - metrics.gpuStartTime)
                circuitBreaker.withLock { breaker in
                    breaker.recordCommitDuration(elapsed)
                }
            } catch {
                return
            }
        }
    }
}

private final class DedicatedRunLoopCoordinator: Sendable {
    private struct LoopState {
        var runLoop: CFRunLoop?
        var shouldStop = false
    }

    private let state = Mutex(LoopState())
    private let ready = DispatchGroup()

    init(stackSize: Int) {
        ready.enter()
        let clampedStack = max(512 * 1024, stackSize)
        let thread = Thread { [weak self] in
            self?.run()
        }
        thread.name = "Graphics.MetalCanvasSurface.RenderThread"
        thread.qualityOfService = .userInteractive
        thread.stackSize = clampedStack
        thread.start()
        ready.wait()
    }

    func perform(_ block: @escaping @Sendable (RunLoop) -> Void) {
        guard let cfRunLoop = state.withLock({ current in current.runLoop }) else { return }
        CFRunLoopPerformBlock(cfRunLoop, CFRunLoopMode.commonModes.rawValue) {
            block(RunLoop.current)
        }
        CFRunLoopWakeUp(cfRunLoop)
    }

    func stop() {
        let cfRunLoop = state.withLock { current -> CFRunLoop? in
            current.shouldStop = true
            return current.runLoop
        }
        if let cfRunLoop {
            CFRunLoopWakeUp(cfRunLoop)
            CFRunLoopStop(cfRunLoop)
        }
    }

    private func run() {
        let currentCF = CFRunLoopGetCurrent()
        state.withLock { current in
            current.runLoop = currentCF
        }
        ready.leave()
        while !state.withLock({ current in current.shouldStop }) {
            CFRunLoopRunInMode(.defaultMode, 0.25, true)
        }
        state.withLock { current in
            current.runLoop = nil
        }
    }
}

@MainActor
private final class DedicatedMetalCanvasView: NSView {
    private var snapshot: DedicatedRenderSnapshot
    private var linkHandler: DedicatedMetalRenderDelegate?
    private var coordinator: DedicatedRunLoopCoordinator?
    private var displayLink: CAMetalDisplayLink?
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
                self.linkHandler = handler
                self.coordinator = DedicatedRunLoopCoordinator(stackSize: stackSize)
                do throws(MetalPipelineError) {
                    try handler.frameRing.residency.attachLayer(metalLayer, to: handler.frameRing.commandQueue, owner: self, evictable: false)
                } catch {
                    return
                }
                let link = CAMetalDisplayLink(metalLayer: metalLayer)
                link.delegate = handler
                self.displayLink = link
                self.coordinator?.perform { runLoop in
                    link.add(to: runLoop, forMode: .common)
                }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func makeBackingLayer() -> CALayer {
        CAMetalLayer()
    }

    func update(with next: DedicatedRenderSnapshot) {
        var resolved = next
        resolved.isAttachedToWindow = unsafe window != nil
        let needsLayerUpdate = snapshot.configuration != resolved.configuration
        snapshot = resolved
        linkHandler?.snapshot.withLock { current in current = resolved }
        if needsLayerUpdate {
            configureLayer(resolved.configuration)
        }
        syncDisplayLink()
    }

    func tearDown() {
        displayLink?.isPaused = true
        displayLink?.invalidate()
        displayLink = nil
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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        var resolved = snapshot
        resolved.isAttachedToWindow = unsafe window != nil
        snapshot = resolved
        linkHandler?.snapshot.withLock { current in current = resolved }
        updateDrawableSize()
        syncDisplayLink()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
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
        metalLayer.contentsScale = scale
        let pixelSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if lastDrawableSize != pixelSize {
            metalLayer.drawableSize = pixelSize
            lastDrawableSize = pixelSize
        }
    }

    private func syncDisplayLink() {
        guard let displayLink else { return }
        let isActive = snapshot.isAttachedToWindow && !snapshot.renderActivity.isPaused && snapshot.budget.permitsShaders && !snapshot.budget.isPaused
        displayLink.isPaused = !isActive
        if isActive {
            displayLink.preferredFrameRateRange = frameRateRange(for: snapshot)
        }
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

    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.surfaceInteractionChannel) private var interactionChannel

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
                    snapshot: DedicatedRenderSnapshot(
                        viewport: presented,
                        context: buildEffectContext(),
                        budget: EffectBudget.resolve(renderActivity: renderActivity, motionPolicy: motionPolicy),
                        renderActivity: renderActivity,
                        configuration: configuration,
                        isAttachedToWindow: true,
                        encoder: encoder,
                    ),
                    stackSize: stackSize,
                )
        }
    }

    private func buildEffectContext() -> EffectContext {
        EffectContext(
            interaction: interactionChannel?.current ?? .idle,
            time: CACurrentMediaTime(),
            theme: EffectTheme(theme: theme, colorScheme: colorScheme, contrast: colorSchemeContrast, pixelLength: pixelLength),
            colorScheme: colorScheme,
            contrast: colorSchemeContrast,
            pixelLength: pixelLength,
            reduceTransparency: reduceTransparency,
            isRTL: layoutDirection == .rightToLeft,
        )
    }
}

private struct DedicatedMetalCanvasRepresentable: NSViewRepresentable {
    let snapshot: DedicatedRenderSnapshot
    let stackSize: Int

    func makeNSView(context _: Context) -> DedicatedMetalCanvasView {
        DedicatedMetalCanvasView(snapshot: snapshot, stackSize: stackSize)
    }

    func updateNSView(_ view: DedicatedMetalCanvasView, context _: Context) {
        view.update(with: snapshot)
    }

    static func dismantleNSView(_ view: DedicatedMetalCanvasView, coordinator _: ()) {
        view.tearDown()
    }
}
