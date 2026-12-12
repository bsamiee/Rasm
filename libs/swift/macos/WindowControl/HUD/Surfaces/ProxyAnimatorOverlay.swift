internal import AppKit
internal import CoreGraphics
internal import Effects
internal import Errors
@unsafe @preconcurrency internal import Metal
internal import Motion
internal import OrderedCollections
internal import ShaderLayout
internal import SwiftUI
internal import WindowLayout
internal import WindowServer
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

enum ProxyTransitionDirection {
    case vanish
    case appear
}

enum ProxyAnimatorStrategy {
    case windowServerTransform(ServerConnection)
    case metalProxyShader
    case hybrid(ServerConnection)
}

// --- [MODELS] --------------------------------------------------------------------------

struct ProxyAnimationItem: Identifiable, Equatable {
    let id: CGWindowID
    var proxy: WindowProxyInstanceInput
    var mode = WindowProxyMode.card
    var direction = ProxyTransitionDirection.vanish

    var shaderProgress: Float {
        switch direction {
        case .vanish: proxy.progress.saturated
        case .appear: 1 - proxy.progress.saturated
        }
    }

    var alpha: Float { (1 - shaderProgress) * proxy.opacity.saturated }

    var transform: CGAffineTransform {
        let (source, target, travel) = (proxy.bounds, proxy.targetBounds, CGFloat(shaderProgress))
        let scale = (x: max(target.width, 1) / max(source.width, 1), y: max(target.height, 1) / max(source.height, 1))
        return proxy.flags.contains(.reduce_motion)
            ? .identity
            : CGAffineTransform(translationX: (target.midX - source.midX) * travel, y: (target.midY - source.midY) * travel).scaledBy(x: 1 + (scale.x - 1) * travel, y: 1 + (scale.y - 1) * travel)
    }

    var operations: [WindowTransactionOperation] { [.transform(id, transform), .alpha(id, alpha)] }

    func instance(in canvas: CGRect) -> WindowProxyInstanceInput {
        var placed = proxy
        (placed.bounds, placed.targetBounds, placed.progress, placed.opacity) = (
            proxy.bounds.flippedTopLeft(in: canvas), proxy.targetBounds.flippedTopLeft(in: canvas), shaderProgress, shaderProgress < 1 ? proxy.opacity.saturated : 0
        )
        return placed
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class ProxyAnimatorController {
    private let style: WindowProxyPassInput
    private let layers: (server: ServerConnection?, overlay: SurfacePanel<ProxyAnimatorOverlayView?>?)

    var isVisible: Bool { layers.overlay?.isPresented ?? false }

    init(
        strategy: ProxyAnimatorStrategy, style: WindowProxyPassInput = WindowProxyPassInput(), makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live
    ) {
        let overlay: @MainActor () -> SurfacePanel<ProxyAnimatorOverlayView?> = {
            SurfacePanel(archetype: .hud, profileOverride: .hudOverlay(), makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { ProxyAnimatorOverlayView?.none }
        }
        self.style = style
        self.layers =
            switch strategy {
            case .windowServerTransform(let server): (server, nil)
            case .metalProxyShader: (nil, overlay())
            case .hybrid(let server): (server, overlay())
            }
    }

    func update(_ items: [ProxyAnimationItem], on canvas: CGRect, texture: (any MTLTexture)? = nil) throws(DomainError<WindowServerReason>) {
        try layers.server?.performTransaction(items.flatMap(\.operations))
        layers.overlay?.updateContent(ProxyAnimatorOverlayView(items: items, texture: texture, canvas: canvas, style: style))
        layers.overlay?.show(at: .frame(canvas))
    }

    func restore(_ windows: some Sequence<CGWindowID>) throws(DomainError<WindowServerReason>) {
        try layers.server?.performTransaction(windows.flatMap { window in [WindowTransactionOperation.transform(window, .identity), .alpha(window, 1)] })
    }

    func dismiss() {
        layers.overlay?.updateContent(nil)
        layers.overlay?.dismiss(animated: false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private extension Float { var saturated: Float { isFinite ? clamped(to: 0...1) : 1 } }

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ProxyAnimatorOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let items: [ProxyAnimationItem]
    let texture: (any MTLTexture)?
    let canvas: CGRect
    let style: WindowProxyPassInput

    var body: some View {
        let batches: [WindowProxyPassInput] = OrderedDictionary(grouping: items, by: \.mode).map { mode, members in
            var batch = style
            (batch.mode, batch.instances) = (mode, members.map { item in item.instance(in: canvas) })
            return batch
        }
        let (proxy, motion): ((any MTLTexture)?, rasm_window_proxy_flags) = (texture, motionPolicy.permitsSpatialMotion ? [] : .reduce_motion)
        HUDMetalCanvas(renderActivity: batches.isEmpty ? .paused : .active) { _, context, _ in
            batches.map { batch -> HUDPass in
                var flagged = batch
                flagged.flags.formUnion([motion, context.reduceTransparency ? .reduce_transparency : []])
                return .windowProxies(flagged, texture: proxy)
            }
        }.allowsHitTesting(false)
    }
}
