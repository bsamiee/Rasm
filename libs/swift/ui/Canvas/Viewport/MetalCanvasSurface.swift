public import CoreGraphics
public import Effects
public import Encoding
public import Foundation
internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalCanvasScheduling: Equatable, Sendable {
    case synchronizedWithOverlays
    case dedicatedRenderThread(stackSize: Int? = nil)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CanvasFrame: Sendable {
    public let frame: Frame
    public let viewport: CanvasViewport
    public let context: EffectContext
    public let budget: EffectBudget
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalCanvasSurface<Overlay: View>: View {
    @Binding private var viewport: CanvasViewport
    @State private var presentedViewport: CanvasViewport?
    private let mode: MetalCanvasScheduling
    private let configuration: MetalSurfaceConfiguration
    private let bundle: Bundle?
    private let contentBounds: CGRect?
    private let isNavigationEnabled: Bool
    private let passes: @Sendable (CanvasFrame) throws(DomainError<MetalPipelineReason>) -> [Pass]
    private let overlay: (CanvasViewport) -> Overlay

    public init(
        viewport: Binding<CanvasViewport>, mode: MetalCanvasScheduling = .synchronizedWithOverlays, configuration: MetalSurfaceConfiguration = .init(), bundle: Bundle? = nil,
        contentBounds: CGRect? = nil, isNavigationEnabled: Bool = true, @PassBuilder passes: @escaping @Sendable (CanvasFrame) throws(DomainError<MetalPipelineReason>) -> [Pass],
        @ContentBuilder overlay: @escaping (CanvasViewport) -> Overlay = { _ in EmptyView() }
    ) {
        _viewport = viewport
        self.mode = mode
        self.configuration = configuration
        self.bundle = bundle
        self.contentBounds = contentBounds
        self.isNavigationEnabled = isNavigationEnabled
        self.passes = passes
        self.overlay = overlay
    }

    public var body: some View {
        let passes = passes
        let build: @Sendable (Frame, CanvasViewport, EffectContext, EffectBudget) throws(DomainError<MetalPipelineReason>) -> [Pass] = {
            frame, viewport, context, budget throws(DomainError<MetalPipelineReason>) in try passes(CanvasFrame(frame: frame, viewport: viewport, context: context, budget: budget))
        }
        let configuration = configuration.with { configuration in
            configuration.contentsGravity = .topLeft
            switch configuration.presentation {
            case .manual: configuration.presentation = .immediate
            case .immediate, .afterMinimumDuration: break
            }
            switch mode {
            case .synchronizedWithOverlays: configuration.presentsWithTransaction = true
            case .dedicatedRenderThread: break
            }
        }
        InfiniteCanvas(
            viewport: $viewport, presentedViewport: presentedViewport, contentBounds: contentBounds, isNavigationEnabled: isNavigationEnabled,
            background: { current in
                let scheduling: MetalSurfaceScheduling<CanvasViewport> =
                    switch mode {
                    case .synchronizedWithOverlays: .onDemandPasses(state: current, bundle: bundle, passes: build)
                    case .dedicatedRenderThread(let stackSize): .dedicatedPasses(stackSize: stackSize ?? MetalSurfaceRenderThread.defaultStackSize, state: current, bundle: bundle, passes: build)
                    }
                MetalSurface(scheduling: scheduling, configuration: configuration) { presentation in withTransaction(\.disablesAnimations, true) { presentedViewport = presentation } }
                    .allowsHitTesting(false)
            }, content: overlay)
    }
}
