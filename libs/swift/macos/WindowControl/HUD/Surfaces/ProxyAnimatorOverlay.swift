internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import OverlayLayout
internal import SwiftUI
internal import WindowServer
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

enum ProxyTransitionDirection {
    case vanish
    case appear
}

enum ProxyAnimatorStrategy {
    case windowServerTransform(ServerConnection)
    case metalProxyShader
    case sampledProxy(ServerConnection)
    case hybrid(ServerConnection)
}

// --- [MODELS] --------------------------------------------------------------------------

struct ProxyAnimationItem: Identifiable, Equatable {
    let id: CGWindowID
    var proxy: WindowProxyInstanceInput
    var mode = WindowProxyMode.card
    var ownerPID: pid_t?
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
        return proxy.flags.contains(.reduceMotion)
            ? .identity
            : CGAffineTransform(translationX: (target.midX - source.midX) * travel, y: (source.midY - target.midY) * travel).scaledBy(x: 1 + (scale.x - 1) * travel, y: 1 + (scale.y - 1) * travel)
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
    private let strategy: ProxyAnimatorStrategy
    private let overlay: SurfacePanel<ProxyAnimatorOverlayView?>?
    private let captures: [CGWindowID: any MTLTexture]
    private var sharedTexture: (any MTLTexture)?
    private var proxyPresented = false

    var isVisible: Bool { overlay?.isPresented ?? false }

    init(
        strategy: ProxyAnimatorStrategy, style: WindowProxyPassInput = WindowProxyPassInput(), captures: [CGWindowID: any MTLTexture] = [:],
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() }, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live
    ) {
        (self.strategy, self.style, self.captures) = (strategy, style, captures)
        overlay =
            switch strategy {
            case .windowServerTransform: nil
            case .metalProxyShader, .sampledProxy, .hybrid:
                SurfacePanel(profile: .hudOverlay(), makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { ProxyAnimatorOverlayView?.none }
            }
    }

    @concurrent nonisolated static func capture(_ items: [ProxyAnimationItem], on connection: ServerConnection, pixelBudget: Int?) async -> [CGWindowID: any MTLTexture] {
        let requests = items.filter(\.proxy.bounds.isFiniteNonEmpty).uniqued(on: \.id)
        switch (requests.isEmpty || (pixelBudget.map { $0 <= 0 } ?? false), MTLCreateSystemDefaultDevice()) {
        case (false, let device?):
            let capture = CaptureService(connection: connection, method: .backingStore, includeChildSheets: false)
            let catalog = await capture.catalog()
            let area = requests.reduce(CGFloat.zero) { total, item in total + item.proxy.bounds.width * item.proxy.bounds.height }
            let budget: CGFloat =
                switch pixelBudget {
                case let total?: CGFloat(total)
                case nil:
                    await MainActor.run {
                        NSScreen.screens.map { screen in
                            let size = screen.convertRectToBacking(screen.frame).size
                            return size.width * size.height
                        }.max() ?? area
                    }
                }
            let density = (budget / area).squareRoot()
            return await withTaskGroup(of: (CGWindowID, (any MTLTexture)?).self) { group in
                requests.forEach { item in
                    let bounds = item.proxy.bounds.applying(.quartzToAppKit)
                    let maximumSide = max(1, Int(exactly: (max(bounds.width, bounds.height) * density).rounded(.down)) ?? 1)
                    group.addTask {
                        let texture = await Result { () async throws(WindowServerError) -> (any MTLTexture)? in
                            let image = try await capture.captureWindow(item.id, region: bounds, longestSide: maximumSide, catalog: catalog, ownerPID: item.ownerPID)
                            return image.bounds == bounds ? try await capture.makeTexture(from: image) : nil
                        }
                        let matched: (any MTLTexture)? =
                            switch texture {
                            case .success(let sample?) where sample.device === device: sample
                            case .success, .failure: nil
                            }
                        return (item.id, matched)
                    }
                }
                return await Dictionary(uniqueKeysWithValues: group).compactMapValues(\.self)
            }
        default: return [:]
        }
    }

    func update(_ items: [ProxyAnimationItem], on canvas: CGRect, texture: (any MTLTexture)? = nil) throws(WindowServerError) {
        sharedTexture = texture ?? sharedTexture
        let renderable = items.compactMap { item -> (ProxyAnimationItem, (any MTLTexture)?)? in
            let sample = captures[item.id] ?? sharedTexture
            return sample != nil || item.mode == .edgePeek ? (item, sample) : nil
        }
        let server: ServerConnection?
        let operations: [WindowTransactionOperation]
        switch strategy {
        case .windowServerTransform(let connection), .hybrid(let connection): (server, operations) = (connection, items.flatMap(\.operations))
        case .sampledProxy(let connection):
            let replaced: Set<CGWindowID> = proxyPresented ? Set(renderable.compactMap { $0.1 == nil ? nil : $0.0.id }) : []
            (server, operations) = (connection, items.flatMap { item in replaced.contains(item.id) ? [.transform(item.id, .identity), .alpha(item.id, 0)] : item.operations })
        case .metalProxyShader: (server, operations) = (nil, [])
        }
        switch (operations.isEmpty, server) {
        case (false, let connection?): try connection.performTransaction(operations)
        case (true, _), (false, nil): ()
        }
        switch (overlay, renderable.isEmpty, strategy) {
        case (let panel?, false, _), (let panel?, true, .metalProxyShader):
            let present: @MainActor @Sendable () -> Void = { [weak self] in self?.proxyPresented = true }
            panel.updateContent(ProxyAnimatorOverlayView(items: renderable, canvas: canvas, style: style, onPresentation: proxyPresented ? nil : present))
            panel.show(at: .frame(canvas))
        default: ()
        }
    }

    func restore(_ items: [ProxyAnimationItem]) throws(WindowServerError) {
        switch (strategy, items.isEmpty) {
        case (.windowServerTransform(let server), false), (.sampledProxy(let server), false), (.hybrid(let server), false):
            try server.performTransaction(items.flatMap { item in [.transform(item.id, .identity), .alpha(item.id, item.proxy.opacity)] })
        default: ()
        }
    }

    func dismiss() {
        overlay?.dismiss(animated: false)
        overlay?.updateContent(nil)
        sharedTexture = nil
        proxyPresented = false
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float { fileprivate var saturated: Self { isFinite ? simd_clamp(self, 0, 1) : 1 } }

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ProxyAnimatorOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let items: [(ProxyAnimationItem, (any MTLTexture)?)]
    let canvas: CGRect
    let style: WindowProxyPassInput
    let onPresentation: (@MainActor @Sendable () -> Void)?

    var body: some View {
        let motion: WindowProxyFlags = motionPolicy.permitsSpatialMotion ? [] : .reduceMotion
        HUDMetalCanvas(renderActivity: items.isEmpty ? .paused : .active, onPresentation: onPresentation) { _, context, _ in
            items.map { item, sample in
                var pass = style
                (pass.mode, pass.instances) = (item.mode, [item.instance(in: canvas)])
                pass.flags.formUnion([motion, context.reduceTransparency ? .reduceTransparency : []])
                return .windowProxies(pass, texture: sample)
            }
        }.allowsHitTesting(false)
    }
}
