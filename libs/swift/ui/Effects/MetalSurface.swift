internal import Appearance
public import CoreGraphics
public import Foundation
@unsafe @preconcurrency public import Metal
public import MetalPipeline
public import Motion
public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public typealias MetalSurfaceEncoder = @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void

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
                case (true, .halfOpen, _), (true, _, true):
                    .open(remainingSkips: cooldownFrames)
                case (true, _, false):
                    phase
                case (false, _, _):
                    .closed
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
    public let pixelFormat: MTLPixelFormat
    public let colorSpace: MetalSurfaceColorSpace
    public let wantsExtendedDynamicRangeContent: Bool
    public let preferredMinimumFrameRate: Float
    public let preferredMaximumFrameRate: Float
    public let preferredFrameRate: Float
    public let presentsWithTransaction: Bool
    public let ringDepth: RingDepth
    public let presentation: DrawablePresentation
    public let frameBudgetSeconds: TimeInterval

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
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class MetalSurfaceView: NSView, CAMetalDisplayLinkDelegate {
    // --- [STATE]

    private var configuration: MetalSurfaceConfiguration
    private var context: EffectContext
    private var budget: EffectBudget
    private var renderActivity: RenderActivity
    private var encoder: MetalSurfaceEncoder
    private var frameRing: FrameRing?
    private var displayLink: CAMetalDisplayLink?
    private var circuitBreaker: GPUCircuitBreaker
    private var lastSubmittedSize: CGSize = .zero
    public private(set) var lastPipelineError: MetalPipelineError?

    // --- [INITIALIZATION]

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        renderActivity: RenderActivity = .active,
        encoder: @escaping MetalSurfaceEncoder,
    ) {
        self.configuration = configuration
        self.context = context
        self.budget = budget
        self.renderActivity = renderActivity
        self.encoder = encoder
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

    public func update(
        configuration: MetalSurfaceConfiguration,
        context: EffectContext,
        budget: EffectBudget,
        renderActivity: RenderActivity,
        encoder: @escaping MetalSurfaceEncoder,
    ) {
        let needsLayerUpdate = self.configuration != configuration
        let budgetChanged = self.configuration.frameBudgetSeconds != configuration.frameBudgetSeconds
        self.configuration = configuration
        self.context = context
        self.budget = budget
        self.renderActivity = renderActivity
        self.encoder = encoder
        if budgetChanged {
            circuitBreaker = GPUCircuitBreaker(frameBudgetSeconds: configuration.frameBudgetSeconds)
        }
        if needsLayerUpdate {
            configureLayer()
        }
        syncDisplayLink()
    }

    public func tearDown() {
        stopDisplayLink()
        if let metalLayer, let frameRing {
            frameRing.residency.detachLayer(metalLayer, from: frameRing.commandQueue)
        }
        frameRing = nil
    }

    public override func layout() {
        super.layout()
        updateDrawableSize()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stopDisplayLink()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isAttachedToWindow {
            updateDrawableSize()
            syncDisplayLink()
        } else {
            stopDisplayLink()
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        stopDisplayLink()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        if isAttachedToWindow {
            updateDrawableSize()
            syncDisplayLink()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    public func metalDisplayLink(_: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        renderFrame(drawable: update.drawable, targetTimestamp: update.targetTimestamp)
    }

    // --- [PRIVATE]

    private var isAttachedToWindow: Bool {
        !isHiddenOrHasHiddenAncestor && (unsafe window != nil)
    }

    private func configureLayer() {
        guard let metalLayer else { return }
        metalLayer.device = metalLayer.device ?? MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = configuration.pixelFormat
        metalLayer.colorspace = configuration.colorSpace.cgColorSpace
        metalLayer.wantsExtendedDynamicRangeContent = configuration.wantsExtendedDynamicRangeContent
        metalLayer.presentsWithTransaction = configuration.presentsWithTransaction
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

    private func syncDisplayLink() {
        guard isAttachedToWindow, !renderActivity.isPaused, budget.permitsShaders, !budget.isPaused else {
            stopDisplayLink()
            return
        }
        if let displayLink {
            displayLink.preferredFrameRateRange = resolvedFrameRateRange()
            displayLink.isPaused = false
        } else if let metalLayer {
            let link = CAMetalDisplayLink(metalLayer: metalLayer)
            link.delegate = self
            link.preferredFrameRateRange = resolvedFrameRateRange()
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    private func stopDisplayLink() {
        displayLink?.isPaused = true
        displayLink?.invalidate()
        displayLink = nil
    }

    private func resolvedFrameRateRange() -> CAFrameRateRange {
        switch (renderActivity, budget) {
            case (.paused, _), (_, .paused), (_, .reduced), (_, .minimal):
                CAFrameRateRange(minimum: 0, maximum: 0, preferred: 0)
            case (.throttled(let hz), _):
                CAFrameRateRange(minimum: Float(max(1, min(hz, 60))), maximum: Float(max(1, hz)), preferred: Float(max(1, hz)))
            case (.active, .balanced):
                CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            case (.active, .full):
                configuration.frameRateRange
        }
    }

    private func renderFrame(drawable: any CAMetalDrawable, targetTimestamp: CFTimeInterval) {
        guard isAttachedToWindow, !renderActivity.isPaused, budget.permitsShaders, !budget.isPaused else { return }
        guard circuitBreaker.shouldAttemptFrame() else { return }
        guard let frameRing else { return }
        let frameBudget = configuration.frameBudgetSeconds
        let drawableSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let activeContext = context
        let activeBudget = budget
        let activeEncoder = encoder
        do throws(MetalPipelineError) {
            guard let slot = try frameRing.tryAcquireSlot() else { return }
            let submissionID = try frameRing.submit(
                slot,
                drawable: drawable,
                presentation: configuration.presentation,
                label: "Effects.MetalSurface",
            ) { graph throws(MetalPipelineError) in
                try activeEncoder(&graph, drawable, drawableSize, targetTimestamp, activeContext, activeBudget)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outcome = await Result { () async throws(MetalPipelineError) in
                    try await frameRing.awaitCompletion(submissionID)
                }
                switch outcome {
                    case .success(let metrics):
                        let elapsed = max(0, metrics.gpuEndTime - metrics.gpuStartTime)
                        circuitBreaker.recordCommitDuration(elapsed)
                    case .failure(let error) where error.reason != .cancelled:
                        lastPipelineError = error
                        circuitBreaker.recordCommitDuration(frameBudget + 1)
                    case .failure:
                        break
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

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalSurface: NSViewRepresentable {
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.surfaceInteractionChannel) private var interactionChannel

    private let configuration: MetalSurfaceConfiguration
    private let encoder: MetalSurfaceEncoder

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        encoder: @escaping MetalSurfaceEncoder,
    ) {
        self.configuration = configuration
        self.encoder = encoder
    }

    public func makeNSView(context _: Context) -> MetalSurfaceView {
        let resolvedContext = buildEffectContext()
        let resolvedBudget = EffectBudget.resolve(renderActivity: renderActivity, motionPolicy: motionPolicy)
        return MetalSurfaceView(
            configuration: configuration,
            context: resolvedContext,
            budget: resolvedBudget,
            renderActivity: renderActivity,
            encoder: encoder,
        )
    }

    public func updateNSView(_ nsView: MetalSurfaceView, context _: Context) {
        let resolvedContext = buildEffectContext()
        let resolvedBudget = EffectBudget.resolve(renderActivity: renderActivity, motionPolicy: motionPolicy)
        nsView.update(
            configuration: configuration,
            context: resolvedContext,
            budget: resolvedBudget,
            renderActivity: renderActivity,
            encoder: encoder,
        )
    }

    public static func dismantleNSView(_ nsView: MetalSurfaceView, coordinator _: ()) {
        nsView.tearDown()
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
