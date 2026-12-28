internal import AppKit
internal import Color
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import OverlayLayout
internal import SwiftUI
internal import WindowServer
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

enum ProxyTransitionDirection {
    case vanish
    case appear

    func progress(_ value: Float) -> Float {
        switch self {
        case .vanish: value.saturated
        case .appear: 1 - value.saturated
        }
    }
}

struct WindowMove: Identifiable, Equatable, Sendable {
    let window: HiddenWindow
    let from: CGRect
    let to: CGRect
    let cornerRadii: BezelRadii

    var id: CGWindowID { window.id }

    func transform(at progress: Float, flags: overlay_flags = []) -> CGAffineTransform {
        let travel = CGFloat(progress.saturated)
        let scale = (x: max(to.width, 1) / max(from.width, 1), y: max(to.height, 1) / max(from.height, 1))
        return flags.contains(.reduce_motion)
            ? .identity : CGAffineTransform(translationX: (to.midX - from.midX) * travel, y: (to.midY - from.midY) * travel).scaledBy(x: 1 + (scale.x - 1) * travel, y: 1 + (scale.y - 1) * travel)
    }

    func instance(in canvas: CGRect, at progress: Float, direction: ProxyTransitionDirection, style: WindowProxyStyle) -> WindowProxyInstanceInput {
        let (source, target) = direction == .vanish ? (from, to) : (to, from)
        return WindowProxyInstanceInput(
            bounds: source.offsetBy(dx: -canvas.minX, dy: -canvas.minY), targetBounds: target.offsetBy(dx: -canvas.minX, dy: -canvas.minY), progress: direction.progress(progress),
            cornerRadii: cornerRadii, opacity: window.alpha.saturated, pixelBlockSize: style.pixelBlockSize, edgePeekExtent: style.edgePeekExtent, feather: style.feather, shadowPad: style.shadowPad)
    }
}

@MainActor @Observable private final class ProxyAnimation {
    var pictures: [(move: WindowMove, sample: (any MTLTexture)?)] = []
    var progress: Float = 0
    var presented: Set<CGWindowID> = []

    func didPresent(_ sampled: Set<CGWindowID>) { presented.formUnion(sampled.intersection(pictures.map(\.move.id))) }
}

@MainActor struct ProxyAnimatorOverlay {
    private let animation: ProxyAnimation
    private let panel: SurfacePanel<ProxyAnimationView>
    private let frame: CGRect

    var presented: Set<CGWindowID> { animation.presented }

    init(_ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, style: WindowProxyStyle, captures: [CGWindowID: any MTLTexture], host: PanelHost) {
        let animation = ProxyAnimation()
        self.animation = animation
        animation.pictures = moves.map { ($0, captures[$0.id]) }
        let bleed = 2 / (NSScreen.screens.map(\.backingScaleFactor).min() ?? 1)
        let shadowExtent = CGFloat(overlay_shadow_reach(style.shadowFeather)) + bleed
        let pad = CGFloat(style.shadowPad) + bleed
        let canvas = animation.pictures.reduce(CGRect.null) { bounds, picture in
            let frame = picture.move.from.union(picture.move.to)
            let shadow = style.shadowColor.alpha > 0 ? frame.insetBy(dx: -shadowExtent, dy: -shadowExtent).offsetBy(dx: CGFloat(style.shadowOffset.x), dy: CGFloat(style.shadowOffset.y)) : .null
            return bounds.union(frame.insetBy(dx: -pad, dy: -pad)).union(shadow)
        }
        panel = SurfacePanel(profile: .hudOverlay(), host: host) { ProxyAnimationView(animation: animation, canvas: canvas, style: style, mode: mode, replacesWindows: rendering == .shader) }
        frame = canvas.applying(.quartzToAppKit)
    }

    @concurrent nonisolated static func capture(_ moves: [WindowMove], on connection: ServerConnection, pixelBudget: Int?) async -> [CGWindowID: any MTLTexture] {
        switch (moves.isEmpty || (pixelBudget.map { $0 <= 0 } ?? false), MTLCreateSystemDefaultDevice()) {
        case (false, let device?):
            let capture = CaptureService(connection: connection, method: .backingStore, includesChildWindows: false)
            let area = moves.reduce(CGFloat.zero) { total, item in total + item.from.width * item.from.height }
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
            let samples = await moves.concurrentMap(maxConcurrent: 4) { item async -> (id: CGWindowID, texture: (any MTLTexture)?) in
                let bounds = item.from
                let maximumSide = max(1, Int(exactly: (max(bounds.width, bounds.height) * density).rounded(.down)) ?? 1)
                let texture = await Result { () async throws(WindowServerError) -> (any MTLTexture)? in
                    let image = try await capture.captureWindow(item.id, options: CaptureOptions(longestSide: maximumSide), ownerPID: item.window.pid)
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

    func show() { (animation.pictures.isEmpty ? nil : panel)?.show(at: .frame(frame)) }

    func advance(to progress: Double, keeping live: Set<CGWindowID>) {
        animation.progress = Float(progress)
        switch animation.pictures.first(where: { !live.contains($0.move.id) }) {
        case nil: ()
        case .some:
            animation.pictures.removeAll { !live.contains($0.move.id) }
            animation.presented.formIntersection(live)
            (animation.pictures.isEmpty ? panel : nil)?.dismiss(animated: false)
        }
    }

    func dismiss() {
        animation.pictures = []
        animation.presented = []
        panel.dismiss(animated: false)
    }
}

private struct ProxyAnimationView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let animation: ProxyAnimation
    let canvas: CGRect
    let style: WindowProxyStyle
    let mode: WindowProxyMode
    let replacesWindows: Bool

    var body: some View {
        let motion: overlay_flags = motionPolicy.permitsMotion ? [] : .reduce_motion
        let sampled = Set(animation.pictures.compactMap { move, sample in sample == nil ? nil : move.id })
        let presented: @MainActor @Sendable () -> Void = { [weak animation] in animation?.didPresent(sampled) }
        HUDMetalCanvas(cadence: animation.progress < 1 ? .display : .demand, onPresentation: replacesWindows && !sampled.isSubset(of: animation.presented) ? presented : nil) { _, context, _ in
            let flags: overlay_flags = [.continuous_corners, motion, context.reduceTransparency ? .reduce_transparency : []]
            let progress = animation.progress
            return animation.pictures.map { move, sample in
                let directions: [ProxyTransitionDirection] = replacesWindows && sample != nil ? [.vanish, .appear] : [.vanish]
                let instances = directions.map { move.instance(in: canvas, at: progress, direction: $0, style: style) }
                return .windowProxies(WindowProxyPassInput(style: style, mode: mode, instances: instances, flags: flags), texture: sample)
            }
        }.allowsHitTesting(false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float { fileprivate var saturated: Self { isFinite ? simd_clamp(self, 0, 1) : 1 } }
