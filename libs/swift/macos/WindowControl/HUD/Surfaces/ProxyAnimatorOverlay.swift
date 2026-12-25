internal import Algorithms
internal import AppKit
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import OverlayLayout
internal import QuartzCore
internal import SwiftUI
internal import WindowServer
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

enum ProxyTransitionDirection {
    case vanish
    case appear
}

enum ProxyAnimatorStrategy {
    case windowServerTransform
    case sampledProxy
    case hybrid
}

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

    func at(_ progress: Double) -> Self {
        var moved = self
        moved.proxy.progress = Float(progress)
        return moved
    }

    func instance(in canvas: CGRect) -> WindowProxyInstanceInput {
        var placed = proxy
        (placed.bounds, placed.targetBounds, placed.progress, placed.opacity) = (
            proxy.bounds.flippedTopLeft(in: canvas), proxy.targetBounds.flippedTopLeft(in: canvas), shaderProgress, shaderProgress < 1 ? proxy.opacity.saturated : 0
        )
        return placed
    }
}

private struct ProxyScene {
    let items: [(item: ProxyAnimationItem, sample: (any MTLTexture)?)]
    let canvas: CGRect
    let style: WindowProxyStyle
    let motion: FrameMotion
    let started: CFTimeInterval

    func passes(at time: CFTimeInterval, flags: WindowProxyFlags) -> [HUDPass] {
        let progress = motion.progress(after: .seconds(time - started))
        return items.map { item, sample in .windowProxies(WindowProxyPassInput(style: style, mode: item.mode, instances: [item.at(progress).instance(in: canvas)], flags: flags), texture: sample) }
    }
}

@MainActor @Observable private final class ProxyAnimation {
    var scene: ProxyScene?
    var isPresented = false
}

@MainActor final class ProxyAnimatorController {
    private let animation: ProxyAnimation
    private let overlay: SurfacePanel<ProxyAnimationView>
    private var moving: (items: [ProxyAnimationItem], replaced: Set<CGWindowID>, connection: ServerConnection)?

    init(host: PanelHost = .live) {
        let animation = ProxyAnimation()
        self.animation = animation
        overlay = SurfacePanel(profile: .hudOverlay(), host: host) { ProxyAnimationView(animation: animation) }
    }

    @concurrent nonisolated static func capture(_ items: [ProxyAnimationItem], on connection: ServerConnection, pixelBudget: Int?) async -> [CGWindowID: any MTLTexture] {
        let requests = items.filter(\.proxy.bounds.isFiniteNonEmpty).uniqued(on: \.id)
        switch (requests.isEmpty || (pixelBudget.map { $0 <= 0 } ?? false), MTLCreateSystemDefaultDevice()) {
        case (false, let device?):
            let capture = CaptureService(connection: connection, method: .backingStore, includesChildWindows: false)
            let catalog = try? await capture.catalog()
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
            let samples = await requests.concurrentMap(maxConcurrent: 4) { item async -> (id: CGWindowID, texture: (any MTLTexture)?) in
                let bounds = item.proxy.bounds.applying(.quartzToAppKit)
                let maximumSide = max(1, Int(exactly: (max(bounds.width, bounds.height) * density).rounded(.down)) ?? 1)
                let texture = await Result { () async throws(WindowServerError) -> (any MTLTexture)? in
                    let image = try await capture.captureWindow(item.id, region: bounds, options: CaptureOptions(longestSide: maximumSide), catalog: catalog, ownerPID: item.ownerPID)
                    return image.bounds == bounds ? try await capture.makeTexture(from: image) : nil
                }
                return switch texture {
                case .success(let sample?) where sample.device === device: (item.id, sample)
                case .success, .failure: (item.id, nil)
                }
            }
            return Dictionary(uniqueKeysWithValues: samples.compactMap { id, texture in texture.map { texture in (id, texture) } })
        default: return [:]
        }
    }

    // --- [MOTION]

    func begin(
        _ items: [ProxyAnimationItem], by strategy: ProxyAnimatorStrategy, on connection: ServerConnection, motion: FrameMotion, style: WindowProxyStyle, captures: [CGWindowID: any MTLTexture],
        in canvas: CGRect
    ) {
        let pictures = items.compactMap { item in captures[item.id] != nil || item.mode == .edgePeek ? (item: item, sample: captures[item.id]) : nil }
        moving = (items, strategy == .sampledProxy ? Set(captures.keys) : [], connection)
        animation.isPresented = false
        switch strategy {
        case .sampledProxy where !pictures.isEmpty, .hybrid where !pictures.isEmpty:
            animation.scene = ProxyScene(items: pictures, canvas: canvas, style: style, motion: motion, started: CACurrentMediaTime())
            overlay.show(at: .frame(canvas))
        case .windowServerTransform, .sampledProxy, .hybrid: animation.scene = nil
        }
    }

    func step(to progress: Double) throws(WindowServerError) {
        switch moving {
        case (let items, let replaced, let connection)?:
            let drawn = animation.isPresented ? replaced : []
            try connection.performTransaction(items.flatMap { item in drawn.contains(item.id) ? [.transform(item.id, .identity), .alpha(item.id, 0)] : item.at(progress).operations })
        case nil: ()
        }
    }

    func restore(_ items: [ProxyAnimationItem]) throws(WindowServerError) {
        try moving?.connection.performTransaction(items.flatMap { item in [.transform(item.id, .identity), .alpha(item.id, item.proxy.opacity)] })
    }

    func end() {
        (animation.scene, animation.isPresented, moving) = (nil, false, nil)
        overlay.dismiss(animated: false)
    }
}

private struct ProxyAnimationView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let animation: ProxyAnimation

    var body: some View {
<<<<<<< rebuild
        let motion: WindowProxyFlags = motionPolicy.permitsMotion ? [] : .reduceMotion
        let scene = animation.scene
        let present: @MainActor @Sendable () -> Void = { [animation] in animation.isPresented = animation.scene != nil }
        HUDMetalCanvas(cadence: scene == nil ? .demand : .display, onPresentation: scene == nil || animation.isPresented ? nil : present) { _, context, _ in
            let flags: WindowProxyFlags = [.continuousCorners, motion, context.reduceTransparency ? .reduceTransparency : []]
            return scene?.passes(at: context.frameTiming?.presentationTimestamp ?? CACurrentMediaTime(), flags: flags) ?? []
||||||| base
        let motion: WindowProxyFlags = motionPolicy.permitsSpatialMotion ? [] : .reduceMotion
        HUDMetalCanvas(onPresentation: onPresentation) { _, context, _ in
            let flags: WindowProxyFlags = [.continuousCorners, motion, context.reduceTransparency ? .reduceTransparency : []]
            return items.map { item, sample in .windowProxies(WindowProxyPassInput(style: style, mode: item.mode, instances: [item.instance(in: canvas)], flags: flags), texture: sample) }
=======
        let motion: OverlayFlags = motionPolicy.permitsSpatialMotion ? [] : .reduceMotion
        HUDMetalCanvas(onPresentation: onPresentation) { _, context, _ in
            let flags: OverlayFlags = [.continuousCorners, motion, context.reduceTransparency ? .reduceTransparency : []]
            return items.map { item, sample in .windowProxies(WindowProxyPassInput(style: style, mode: item.mode, instances: [item.instance(in: canvas)], flags: flags), texture: sample) }
>>>>>>> shaders
        }.allowsHitTesting(false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float { fileprivate var saturated: Self { isFinite ? simd_clamp(self, 0, 1) : 1 } }
