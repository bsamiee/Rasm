public import AppKit
public import CoreGraphics
internal import Effects
internal import Errors
internal import Foundation
public import Metal
internal import MetalPipeline
internal import Motion
internal import OrderedCollections
internal import os
public import SwiftUI
public import WindowLayout
public import WindowServer
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum ProxyTransitionDirection: Hashable, Sendable {
    case vanish
    case appear
}

public enum ProxyAnimatorStrategy: Hashable, Sendable {
    case windowServerTransform
    case metalProxyShader
    case hybrid
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ProxyAnimationItem: Identifiable, Equatable, Sendable {
    public let id: CGWindowID
    public let bounds: CGRect
    public let targetBounds: CGRect
    public let uvBounds: CGRect
    public let cornerRadii: BezelRadii
    public let mode: WindowProxyMode
    public let direction: ProxyTransitionDirection
    public let edge: OverlayEdgeDirection
    public let progress: Float
    public let opacity: Float
    public let pixelBlockSize: Float
    public let edgePeekExtent: Float
    public let feather: Float
    public let shadowPad: Float
    public let hovered: Bool
    public let selected: Bool
    public let reduceMotion: Bool
    public let reduceTransparency: Bool

    public init(
        id: CGWindowID,
        bounds: CGRect,
        targetBounds: CGRect,
        progress: Float,
        mode: WindowProxyMode = .card,
        direction: ProxyTransitionDirection = .vanish,
        edge: OverlayEdgeDirection = .bottom,
        uvBounds: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        cornerRadii: BezelRadii = .uniform(12),
        opacity: Float = 1,
        pixelBlockSize: Float = 6,
        edgePeekExtent: Float = 12,
        feather: Float = 0.18,
        shadowPad: Float = 12,
        hovered: Bool = false,
        selected: Bool = false,
        reduceMotion: Bool = false,
        reduceTransparency: Bool = false,
    ) {
        self.id = id
        self.bounds = bounds
        self.targetBounds = targetBounds
        self.uvBounds = uvBounds
        self.cornerRadii = cornerRadii
        self.mode = mode
        self.direction = direction
        self.edge = edge
        self.progress = progress
        self.opacity = opacity
        self.pixelBlockSize = pixelBlockSize
        self.edgePeekExtent = edgePeekExtent
        self.feather = feather
        self.shadowPad = shadowPad
        self.hovered = hovered
        self.selected = selected
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
    }
}

public struct ProxyServerEvaluation: Equatable, Sendable {
    public let windowID: CGWindowID
    public let transform: CGAffineTransform
    public let alpha: Float
    public let shaderProgress: Float
    public let isCompleted: Bool

    public init(
        windowID: CGWindowID,
        transform: CGAffineTransform,
        alpha: Float,
        shaderProgress: Float,
        isCompleted: Bool,
    ) {
        self.windowID = windowID
        self.transform = transform
        self.alpha = alpha
        self.shaderProgress = shaderProgress
        self.isCompleted = isCompleted
    }
}

public struct ProxyAnimatorConfiguration: Equatable, Sendable {
    public let rimColor: SIMD4<Float>
    public let shadowColor: SIMD4<Float>
    public let burnColor: SIMD4<Float>
    public let shadowFeather: Float
    public let rimWidth: Float
    public let hdrBoost: Float
    public let burnEmberWidth: Float
    public let shadowOffset: SIMD2<Float>

    public init(
        rimColor: SIMD4<Float> = SIMD4(1, 1, 1, 0.35),
        shadowColor: SIMD4<Float> = SIMD4(0, 0, 0, 0.28),
        burnColor: SIMD4<Float> = SIMD4(1, 0.48, 0.14, 0.92),
        shadowFeather: Float = 8,
        rimWidth: Float = 1.5,
        hdrBoost: Float = 0.15,
        burnEmberWidth: Float = 1.5,
        shadowOffset: SIMD2<Float> = SIMD2(0, 2),
    ) {
        self.rimColor = rimColor
        self.shadowColor = shadowColor
        self.burnColor = burnColor
        self.shadowFeather = shadowFeather
        self.rimWidth = rimWidth
        self.hdrBoost = hdrBoost
        self.burnEmberWidth = burnEmberWidth
        self.shadowOffset = shadowOffset
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@Observable
@MainActor
public final class ProxyAnimatorController {
    private static let logger = Logger(subsystem: "WindowHUD", category: "ProxyAnimator")

    public var configuration: ProxyAnimatorConfiguration
    public var strategy: ProxyAnimatorStrategy
    public var items: [ProxyAnimationItem]
    public var proxyTexture: (any MTLTexture)?
    public var canvasBounds: CGRect?
    public private(set) var lastTransactionError: String?

    private var connection: ServerConnection?

    public init(
        configuration: ProxyAnimatorConfiguration = ProxyAnimatorConfiguration(),
        strategy: ProxyAnimatorStrategy = .hybrid,
        items: [ProxyAnimationItem] = [],
        proxyTexture: (any MTLTexture)? = nil,
        canvasBounds: CGRect? = nil,
        connection: ServerConnection? = nil,
    ) {
        self.configuration = configuration
        self.strategy = strategy
        self.items = items
        self.proxyTexture = proxyTexture
        self.canvasBounds = canvasBounds
        self.connection = connection
    }

    public func update(items: [ProxyAnimationItem], proxyTexture: (any MTLTexture)? = nil) {
        self.items = items
        if let proxyTexture {
            self.proxyTexture = proxyTexture
        }
        switch strategy {
            case .windowServerTransform, .hybrid:
                applyWindowServerTransforms(items)
            case .metalProxyShader:
                break
        }
    }

    public func applyWindowServerTransforms(_ activeItems: [ProxyAnimationItem]) {
        guard !activeItems.isEmpty else { return }
        let evaluations = activeItems.map(ProxyTransformGeometry.evaluateWindowServer)
        let operations = ProxyTransformGeometry.makeTransactionOperations(evaluations)
        guard !operations.isEmpty else { return }
        do throws(DomainError<WindowServerReason>) {
            let server = try resolveConnection()
            try server.performTransaction(operations)
            lastTransactionError = nil
        } catch {
            lastTransactionError = String(describing: error)
            Self.logger.error("Proxy transaction failed: \(String(describing: error), privacy: .public)")
        }
    }

    public func restoreWindow(_ windowID: CGWindowID) {
        do throws(DomainError<WindowServerReason>) {
            let server = try resolveConnection()
            try server.setWindowTransform(windowID, transform: .identity)
            try server.setWindowAlpha(windowID, alpha: 1)
            lastTransactionError = nil
        } catch {
            lastTransactionError = String(describing: error)
            Self.logger.error("Proxy restore failed: \(String(describing: error), privacy: .public)")
        }
    }

    public func clear() {
        items = []
        proxyTexture = nil
        canvasBounds = nil
    }

    public func makeSurfacePanel(
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live,
    ) -> SurfacePanel<ProxyAnimatorOverlayView> {
        let controller = self
        return SurfacePanel(
            archetype: .hud,
            profileOverride: .hudOverlay(),
            makePanel: makePanel,
            spaceBinder: spaceBinder,
            presenter: presenter,
        ) {
            ProxyAnimatorOverlayView(controller: controller)
        }
    }

    public func present(
        panel: SurfacePanel<ProxyAnimatorOverlayView>,
        on displayFrame: CGRect,
    ) {
        canvasBounds = displayFrame
        panel.presentOrUpdate(frame: displayFrame)
    }

    private func resolveConnection() throws(DomainError<WindowServerReason>) -> ServerConnection {
        if let connection {
            return connection
        }
        let created = try ServerConnection()
        connection = created
        return created
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ProxyTransformGeometry: Sendable {
    public static func clampedProgress(_ raw: Float) -> Float {
        raw.isFinite ? min(max(raw, 0), 1) : 1
    }

    public static func normalizedShaderProgress(
        _ rawProgress: Float,
        direction: ProxyTransitionDirection,
    ) -> Float {
        let clamped = clampedProgress(rawProgress)
        return switch direction {
            case .vanish: clamped
            case .appear: 1 - clamped
        }
    }

    public static func effectiveAlpha(
        shaderProgress: Float,
        opacity: Float,
    ) -> Float {
        let clampedOpacity = clampedProgress(opacity)
        let clampedProgress = clampedProgress(shaderProgress)
        return clampedProgress >= 1 ? 0 : (1 - clampedProgress) * clampedOpacity
    }

    public static func evaluateWindowServer(_ item: ProxyAnimationItem) -> ProxyServerEvaluation {
        let shaderProgress = normalizedShaderProgress(item.progress, direction: item.direction)
        let t = CGFloat(shaderProgress)
        let sourceWidth = max(item.bounds.width, 1)
        let sourceHeight = max(item.bounds.height, 1)
        let targetWidth = max(item.targetBounds.width, 1)
        let targetHeight = max(item.targetBounds.height, 1)

        let scaleX = 1 + (targetWidth / sourceWidth - 1) * t
        let scaleY = 1 + (targetHeight / sourceHeight - 1) * t
        let dx = (item.targetBounds.midX - item.bounds.midX) * t
        let dy = (item.targetBounds.midY - item.bounds.midY) * t

        let transform =
            item.reduceMotion
            ? CGAffineTransform.identity
            : CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scaleX, y: scaleY)

        return ProxyServerEvaluation(
            windowID: item.id,
            transform: transform,
            alpha: effectiveAlpha(shaderProgress: shaderProgress, opacity: item.opacity),
            shaderProgress: shaderProgress,
            isCompleted: clampedProgress(item.progress) >= 1,
        )
    }

    public static func makeTransactionOperations(
        _ evaluations: [ProxyServerEvaluation]
    ) -> [WindowTransactionOperation] {
        evaluations.flatMap { evaluation in
            [
                WindowTransactionOperation.transform(evaluation.windowID, evaluation.transform),
                WindowTransactionOperation.alpha(evaluation.windowID, evaluation.alpha),
            ]
        }
    }

    public static func boundingRect(for items: [ProxyAnimationItem]) -> CGRect? {
        items.first.map { first in
            items.dropFirst().reduce(first.bounds.union(first.targetBounds)) { partial, item in
                partial.union(item.bounds).union(item.targetBounds)
            }
        }
    }

    public static func makeInstanceInput(
        _ item: ProxyAnimationItem,
        in canvasBounds: CGRect? = nil,
    ) -> WindowProxyInstanceInput {
        let shaderProgress = normalizedShaderProgress(item.progress, direction: item.direction)
        let flags = WindowProxyPassFlags.continuousCorners
            .union(item.hovered ? .hovered : [])
            .union(item.selected ? .selected : [])
            .union(item.reduceMotion ? .reduceMotion : [])
            .union(item.reduceTransparency ? .reduceTransparency : [])
        let resolvedBounds = canvasBounds.map { canvas in item.bounds.flippedTopLeft(in: canvas) } ?? item.bounds
        let resolvedTargetBounds = canvasBounds.map { canvas in item.targetBounds.flippedTopLeft(in: canvas) } ?? item.targetBounds

        return WindowProxyInstanceInput(
            bounds: resolvedBounds,
            targetBounds: resolvedTargetBounds,
            progress: shaderProgress,
            uvBounds: item.uvBounds,
            cornerRadii: item.cornerRadii,
            opacity: shaderProgress >= 1 ? 0 : clampedProgress(item.opacity),
            pixelBlockSize: item.pixelBlockSize,
            edgePeekExtent: item.edgePeekExtent,
            feather: item.feather,
            shadowPad: item.shadowPad,
            edge: item.edge,
            flags: flags,
        )
    }

    public static func makePassInput(
        items: [ProxyAnimationItem],
        viewport: HUDOverlayViewport,
        canvasBounds: CGRect? = nil,
        configuration: ProxyAnimatorConfiguration = ProxyAnimatorConfiguration(),
        modeOverride: WindowProxyMode? = nil,
    ) -> WindowProxyPassInput {
        let resolvedMode: WindowProxyMode = modeOverride ?? items.first?.mode ?? .card
        let mappedInstances = items.map { item in makeInstanceInput(item, in: canvasBounds) }
        return WindowProxyPassInput(
            viewport: viewport,
            rimColor: configuration.rimColor,
            shadowColor: configuration.shadowColor,
            burnColor: configuration.burnColor,
            mode: resolvedMode,
            instances: mappedInstances,
            shadowFeather: configuration.shadowFeather,
            rimWidth: configuration.rimWidth,
            hdrBoost: configuration.hdrBoost,
            burnEmberWidth: configuration.burnEmberWidth,
            shadowOffset: configuration.shadowOffset,
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ProxyAnimatorOverlayView: View {
    private let controller: ProxyAnimatorController

    public init(controller: ProxyAnimatorController) {
        self.controller = controller
    }

    public var body: some View {
        let activeItems = controller.items
        let activeTexture = controller.proxyTexture
        let activeConfiguration = controller.configuration
        let activeCanvasBounds = controller.canvasBounds
        let rendersMetalProxy = controller.strategy != .windowServerTransform && !activeItems.isEmpty
        let displayBoundsSize =
            activeCanvasBounds?.size
            ?? ProxyTransformGeometry.boundingRect(for: activeItems)?.size
            ?? CGSize(width: 1, height: 1)
        let renderActivity: RenderActivity = rendersMetalProxy ? .active : .paused

        HUDMetalCanvas(renderActivity: renderActivity) { graph, drawable, drawableSize, _, _, _ throws(MetalPipelineError) in
            guard rendersMetalProxy else { return }
            let target = drawable.texture
            let pixelFormat = target.pixelFormat
            let device = target.device
            let viewport = HUDOverlayViewport(
                drawableSize: drawableSize,
                pointSize: displayBoundsSize,
            )
            let batches: [(mode: WindowProxyMode, items: [ProxyAnimationItem], pipeline: any MTLRenderPipelineState)] =
                OrderedDictionary(grouping: activeItems, by: \.mode).compactMap { mode, modeItems in
                    HUDPipelineRegistry.shared.cachedPipeline(
                        for: .windowProxy(mode: mode),
                        pixelFormat: pixelFormat,
                        device: device,
                    ).map { pipeline in (mode: mode, items: modeItems, pipeline: pipeline) }
                }
            for (index, batch) in batches.enumerated() {
                let passInput = ProxyTransformGeometry.makePassInput(
                    items: batch.items,
                    viewport: viewport,
                    canvasBounds: activeCanvasBounds,
                    configuration: activeConfiguration,
                    modeOverride: batch.mode,
                )
                try HUDPasses.encodeWindowProxies(
                    passInput,
                    texture: activeTexture,
                    pipeline: batch.pipeline,
                    target: target,
                    into: &graph,
                    loadAction: index == 0 ? .clear : .load,
                )
            }
        }
        .allowsHitTesting(false)
    }
}
