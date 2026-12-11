internal import CoreGraphics
public import Effects
internal import Foundation
public import MetalPipeline
@unsafe @preconcurrency public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalCanvasRenderMode: Equatable, Hashable, Sendable {
    public static let defaultRenderThreadStackSize = MetalSurfaceRenderThread.defaultStackSize
    public static let minimumRenderThreadStackSize = MetalSurfaceRenderThread.minimumStackSize

    case synchronizedWithOverlays
    case dedicatedRenderThread(stackSize: Int = defaultRenderThreadStackSize)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalCanvasSurface<Overlay: View>: View {
    @Binding private var viewport: CanvasViewport
    private let mode: MetalCanvasRenderMode
    private let configuration: MetalSurfaceConfiguration
    private let contentBounds: CGRect?
    private let isNavigationEnabled: Bool
    private let encoder:
        @Sendable (
            inout PassGraph,
            any CAMetalDrawable,
            CGSize,
            CFTimeInterval,
            CanvasViewport,
            EffectContext,
            EffectBudget,
        ) throws(MetalPipelineError) -> Void
    private let overlay: (CanvasViewport) -> Overlay

    public init(
        viewport: Binding<CanvasViewport>,
        mode: MetalCanvasRenderMode = .synchronizedWithOverlays,
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        contentBounds: CGRect? = nil,
        isNavigationEnabled: Bool = true,
        encoder:
            @escaping @Sendable (
                inout PassGraph,
                any CAMetalDrawable,
                CGSize,
                CFTimeInterval,
                CanvasViewport,
                EffectContext,
                EffectBudget,
            ) throws(MetalPipelineError) -> Void,
        @ContentBuilder overlay: @escaping (CanvasViewport) -> Overlay = { _ in EmptyView() },
    ) {
        _viewport = viewport
        self.mode = mode
        self.configuration = configuration
        self.contentBounds = contentBounds
        self.isNavigationEnabled = isNavigationEnabled
        self.encoder = encoder
        self.overlay = overlay
    }

    public var body: some View {
        InfiniteCanvas(
            viewport: $viewport,
            contentBounds: contentBounds,
            isNavigationEnabled: isNavigationEnabled,
            background: { currentViewport in
                metalLayerHost(for: currentViewport)
            },
            content: { currentViewport in
                overlay(currentViewport)
            },
        )
    }

    @ViewBuilder
    private func metalLayerHost(for currentViewport: CanvasViewport) -> some View {
        let capturedEncoder = encoder
        switch mode {
            case .synchronizedWithOverlays:
                let syncedConfig = configuration.with { config in config.presentsWithTransaction = true }
                MetalSurface<CanvasViewport>(
                    scheduling: .onDemand { graph, drawable, size, timestamp, context, budget throws(MetalPipelineError) in
                        try capturedEncoder(&graph, drawable, size, timestamp, currentViewport, context, budget)
                    },
                    configuration: syncedConfig,
                )
            case .dedicatedRenderThread(let stackSize):
                MetalSurface<CanvasViewport>(
                    scheduling: .dedicatedThread(stackSize: stackSize, state: currentViewport) { graph, drawable, size, timestamp, state, context, budget throws(MetalPipelineError) in
                        try capturedEncoder(&graph, drawable, size, timestamp, state, context, budget)
                    },
                    configuration: configuration,
                )
        }
    }
}
