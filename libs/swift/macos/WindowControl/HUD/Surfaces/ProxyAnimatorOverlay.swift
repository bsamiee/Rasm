internal import AppKit
public import Color
internal import Concurrency
public import CoreGraphics
public import Desktop
public import Effects
internal import EffectsLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Observation
internal import Rendering
internal import ShadingLayout
public import SwiftUI
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowProxyMode: String, CaseIterable, Codable, Sendable {
    case card
    case genie
    case dissolve
    case burn
    case wipe
    case pixelate
    case circle
    case edgePeek
}

@MemberwiseInit(.public) public struct WindowTravel: Equatable, Sendable {
    public var from: CGRect
    public var to: CGRect
    public var cornerRadii: BezelRadii = .zero
    public var vanishes = false

    public var edge: SwiftUI.Edge {
        let right: CGFloat = (to.midX - from.midX) / max(from.width, 1)
        let down: CGFloat = (to.midY - from.midY) / max(from.height, 1)
        return switch abs(right) > abs(down) {
        case true: right > 0 ? .trailing : .leading
        case false: down >= 0 ? .bottom : .top
        }
    }

    public func frame(at progress: Double) -> CGRect {
        let mixed = { (from: CGFloat, to: CGFloat) in from + (to - from) * CGFloat(progress) }
        return CGRect(x: mixed(from.minX, to.minX), y: mixed(from.minY, to.minY), width: mixed(from.width, to.width), height: mixed(from.height, to.height))
    }
}

@MemberwiseInit(.public) public struct WindowProxyLook: Sendable {
    public enum Way: Sendable {
        case moving
        case handedOver
        case carried
    }

    public var transition: (any PairedTransition)? = nil
    public var way: Way = .moving
    public var layer: LayerBody = LayerBody(surface: nil)
}

public struct WindowProxyStyle: Codable, Equatable, Sendable {
    @MemberwiseInit(.public) public struct GenieTiming: Codable, Equatable, Sendable {
        public var near: ClosedRange<Float> = 0...0.55
        public var far: ClosedRange<Float> = 0.35...1
        public var fadeStart: Float = 0.85
    }

    @MemberwiseInit(.public) public struct RevealPattern: Codable, Equatable, Sendable {
        public var grainSize: Float = 0
        public var burnDirectionalShare: Float = 0.35
    }

    public static let standard = Self()

    public var rimColor = PerceptualColor(gamut: .displayP3, linear: SIMD3(1, 1, 1), alpha: 0.35)
    public var shadowColor = PerceptualColor(gamut: .displayP3, linear: .zero, alpha: 0.28)
    public var burnColor = PerceptualColor(gamut: .displayP3, linear: SIMD3(1, 0.48, 0.14), alpha: 0.92)
    public var shadowFeather: Float = 8
    public var rimWidth: Float = 1.5
    public var hdrBoost: Float = 0.15
    public var burnEmberWidth: Float = 1.5
    public var shadowOffset = SIMD2<Float>(0, 2)
    public var pixelBlockSize: Float = 6
    public var edgePeekExtent: Float = 12
    public var feather: Float = 0.18
    public var shadowPad: Float = 12
    public var genieTiming: GenieTiming?
    public var revealPattern: RevealPattern?
    public var pixelBlockGrowth: Float?

    public init() {}

    mutating func clamp() {
        (shadowFeather, rimWidth, hdrBoost, burnEmberWidth, edgePeekExtent, feather, shadowPad) = clampedHUDMetrics(
            shadowFeather, rimWidth, hdrBoost, burnEmberWidth, edgePeekExtent, feather, shadowPad)
        pixelBlockSize = clampedHUDMetric(pixelBlockSize, minimum: 1)
    }
}

public struct WindowProxy: View {
    @Environment(\.motionPolicy) private var motionPolicy

    private let picture: any MTLTexture
    private let arriving: (any MTLTexture)?
    private let travel: WindowTravel
    private let progress: Double
    private let mode: WindowProxyMode
    private let style: WindowProxyStyle
    private let looks: OverlayLooks
    private let onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)?

    public init(
        _ picture: any MTLTexture, arriving: (any MTLTexture)? = nil, from: CGRect, to: CGRect, progress: Double, cornerRadii: BezelRadii = .zero, vanishes: Bool = false,
        mode: WindowProxyMode = .genie, style: WindowProxyStyle = .standard, looks: OverlayLooks = .standard,
        onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)? = nil
    ) {
        self.picture = picture
        self.arriving = arriving
        travel = WindowTravel(from: from, to: to, cornerRadii: cornerRadii, vanishes: vanishes)
        self.progress = progress
        self.mode = mode
        self.style = style
        self.looks = looks
        self.onPresentation = onPresentation
    }

    public var body: some View {
        RegionSurface(
            travel.groups(showing: picture, arriving: arriving, at: progress, as: mode, style, looks: looks, moves: motionPolicy.permitsMotion), onPresentation: onPresentation
        ).environment(\.layoutDirection, .leftToRight)
    }
}

struct WindowMove: Identifiable, Equatable, Sendable {
    let window: HiddenWindow
    let from: CGRect
    let to: CGRect
    let cornerRadii: BezelRadii

    var id: CGWindowID { window.id }

    func transform(at progress: Float) -> CGAffineTransform {
        let travel = CGFloat(progress.isFinite ? min(max(progress, 0), 1) : 1)
        let scale = (x: max(to.width, 1) / max(from.width, 1), y: max(to.height, 1) / max(from.height, 1))
        return CGAffineTransform(translationX: (to.midX - from.midX) * travel, y: (to.midY - from.midY) * travel).scaledBy(x: 1 + (scale.x - 1) * travel, y: 1 + (scale.y - 1) * travel)
    }

    func travel(in canvas: CGRect) -> WindowTravel {
        WindowTravel(from: from.offsetBy(dx: -canvas.minX, dy: -canvas.minY), to: to.offsetBy(dx: -canvas.minX, dy: -canvas.minY), cornerRadii: cornerRadii)
    }
}

@MainActor @Observable private final class ProxyAnimation {
    var pictures: [(move: WindowMove, sample: (any MTLTexture)?)] = []
    var progress: Double = 0
    var presented: Set<CGWindowID> = []

    func didPresent(_ sampled: Set<CGWindowID>) { presented.formUnion(sampled.intersection(pictures.map(\.move.id))) }
}

@MainActor struct ProxyAnimatorOverlay {
    private let animation: ProxyAnimation
    private let panel: SurfacePanel<ProxyAnimationView>
    private let frame: CGRect

    var presented: Set<CGWindowID> { animation.presented }

    init(
        _ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, style: WindowProxyStyle, looks: OverlayLooks = .standard, captures: [CGWindowID: any MTLTexture],
        host: PanelHost
    ) {
        let animation = ProxyAnimation()
        self.animation = animation
        animation.pictures = moves.map { ($0, captures[$0.id]) }
        let bleed = 2 / (NSScreen.screens.map(\.backingScaleFactor).min() ?? 1)
        let travels = moves.map { move in move.travel(in: .zero) }
        let canvas = travels.reduce(CGRect.null) { bounds, travel in bounds.union(travel.canvas(margin: travel.margin(looks: looks, as: mode, style) + bleed)) }
        let replacesWindows = rendering == .shader || travels.contains { travel in looks.proxy(travel, mode, style).way != .moving }
        panel = SurfacePanel(profile: .hudOverlay(), host: host) {
            ProxyAnimationView(animation: animation, canvas: canvas, style: style, looks: looks, mode: mode, replacesWindows: replacesWindows)
        }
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
        animation.progress = progress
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
    let looks: OverlayLooks
    let mode: WindowProxyMode
    let replacesWindows: Bool

    var body: some View {
        let sampled = Set(animation.pictures.compactMap { move, sample in sample == nil ? nil : move.id })
        let groups = animation.pictures.flatMap { move, sample in
            move.travel(in: canvas).groups(showing: sample, at: animation.progress, as: mode, style, looks: looks, opacity: Double(move.window.alpha), moves: motionPolicy.permitsMotion)
        }
        let presented: @MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void = { [weak animation] shown in
            switch shown?.presented {
            case .some: animation?.didPresent(sampled)
            case nil: ()
            }
        }
        RegionSurface(groups, onPresentation: replacesWindows && !sampled.isSubset(of: animation.presented) ? presented : nil).environment(\.layoutDirection, .leftToRight).allowsHitTesting(false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGIONS]

extension WindowTravel {
    fileprivate func margin(looks: OverlayLooks, as mode: WindowProxyMode, _ style: WindowProxyStyle) -> CGFloat {
        let widest = effect_layer_region(CGRect(x: 0, y: 0, width: max(from.width, to.width, 1), height: max(from.height, to.height, 1)), radii: cornerRadii.rectangle)
        return max(RegionGroup(widest, layer: looks.proxy(self, mode, style).layer).spread(), CGFloat(style.shadowPad))
    }

    fileprivate func grown(by margin: CGFloat) -> Self {
        let scale = CGSize(width: to.width / max(from.width, 1), height: to.height / max(from.height, 1))
        return Self(
            from: from.insetBy(dx: -margin, dy: -margin), to: to.insetBy(dx: -margin * scale.width, dy: -margin * scale.height), cornerRadii: cornerRadii, vanishes: vanishes)
    }

    fileprivate func canvas(margin: CGFloat) -> CGRect {
        let whole = grown(by: margin)
        return whole.from.union(whole.to).union(to.insetBy(dx: -margin, dy: -margin))
    }

    fileprivate func offset(by distance: CGSize) -> Self {
        Self(from: from.offsetBy(dx: distance.width, dy: distance.height), to: to.offsetBy(dx: distance.width, dy: distance.height), cornerRadii: cornerRadii, vanishes: vanishes)
    }

    func groups(
        showing picture: (any MTLTexture)?, arriving: (any MTLTexture)? = nil, at progress: Double, as mode: WindowProxyMode, _ style: WindowProxyStyle, looks: OverlayLooks = .standard,
        opacity: Double = 1, moves: Bool = true
    ) -> [RegionGroup] {
        let share = progress.isFinite ? min(max(progress, 0), 1) : 1
        let look = looks.proxy(self, mode, style)
        let shown = { (picture: any MTLTexture) in RegionPicture.picture(.texture(picture)) }
        let (first, second) = (picture.map(shown), (arriving ?? picture).map(shown))
        let window = { (frame: CGRect, picture: RegionPicture?, opacity: Double) in
            RegionGroup(effect_layer_region(frame, radii: cornerRadii.rectangle), layer: look.layer, picture: picture, opacity: opacity)
        }
        let margin = self.margin(looks: looks, as: mode, style)
        let dressed = { (frame: CGRect, picture: RegionPicture) in RegionPicture.sheet([window(CGRect(x: margin, y: margin, width: frame.width, height: frame.height), picture, 1)]) }
        let changing = { (frame: CGRect, transition: any PairedTransition, leaving: RegionPicture, arriving: RegionPicture?) in
            RegionGroup(frame: frame.insetBy(dx: -margin, dy: -margin), picture: .change(transition, from: leaving, to: arriving, progress: share), opacity: opacity)
        }
        let leaves: Bool = share < 0.5
        switch (moves, look.transition, look.way, first, second) {
        case (false, _, _, _, _):
            let seen: Double = leaves ? 1 - 2 * share : 2 * share - 1
            return vanishes && !leaves ? [] : [leaves ? window(from, first, opacity * seen) : window(to, second, opacity * seen)]
        case (true, let transition?, .handedOver, let first?, let second?):
            let (gone, come) = (changing(from, transition, dressed(from, first), nil), changing(to, transition, .sheet([]), dressed(to, second)))
            return vanishes ? [gone] : [gone, come]
        case (true, .some, .carried, let first?, _):
            let canvas = self.canvas(margin: margin)
            let placed = grown(by: margin).offset(by: CGSize(width: -canvas.minX, height: -canvas.minY))
            return looks.proxy(placed, mode, style).transition.map { transition in
                [RegionGroup(frame: canvas, picture: .change(transition, from: dressed(from, first), progress: share, within: placed.from), opacity: opacity)]
            } ?? []
        case (true, let transition?, .moving, let first?, _) where vanishes: return [changing(frame(at: share), transition, dressed(frame(at: share), first), nil)]
        case (true, let transition?, _, let first?, let second?): return [window(frame(at: share), .change(transition, from: first, to: second, progress: share), opacity)]
        case (true, _, _, _, _):
            let (shown, seen): (RegionPicture?, Double) = (arriving == nil || leaves ? first : second, vanishes ? 1 - share : 1)
            return [window(frame(at: share), shown, opacity * seen)]
        }
    }
}

// --- [LOOKS]

extension WindowProxyStyle {
    public func standardLook(of travel: WindowTravel, as mode: WindowProxyMode) -> WindowProxyLook {
        let shadow = LayerStyle.shadow(
            .stated(Color(cgColor: shadowColor.cgColor)), radius: 3 * CGFloat(shadowFeather), offset: CGSize(width: CGFloat(shadowOffset.x), height: CGFloat(shadowOffset.y)), opacity: 1
        ).cutOut
        let rim = LayerStyle.stroke(RegionLine(thickness: CGFloat(rimWidth), side: -1), color: .stated(Color(cgColor: rimColor.cgColor)))
        let styles: [LayerStyle?] = [shadowColor.alpha > 0 ? shadow : nil, rimWidth > 0 && rimColor.alpha > 0 ? rim : nil, mode == .edgePeek ? handle(on: travel) : nil]
        let layer = LayerBody(surface: nil, styles: styles.compactMap(\.self))
        let (pattern, softness) = (revealPattern ?? RevealPattern(), clampedHUDMetric(feather))
        let (side, softened) = (Float(max(1, min(travel.from.width, travel.from.height))), 2 * softness / (1 + 2 * softness))
        let grain = pattern.grainSize > 0 ? pattern.grainSize / side : nil
        let heading: Float =
            switch travel.edge {
            case .bottom: .pi / 2
            case .top: -.pi / 2
            case .leading: .pi
            case .trailing: 0
            }
        switch mode {
        case .card, .edgePeek: return WindowProxyLook(layer: layer)
        case .genie:
            let timing = genieTiming ?? GenieTiming()
            let limits = { (range: ClosedRange<Float>) in min(1, clampedHUDMetric(range.lowerBound))...min(1, clampedHUDMetric(range.upperBound)) }
            let genie = GenieTransition(
                target: travel.to, edge: travel.edge, near: limits(timing.near), far: limits(timing.far), fade: travel.vanishes ? min(1, clampedHUDMetric(timing.fadeStart))...1 : 0...0,
                kept: travel.vanishes ? 0 : 1)
            return WindowProxyLook(transition: genie, way: .carried, layer: layer)
        case .pixelate:
            let pixels = PictureTransition<FlatGeometry>.pixelate.with { picture in
                picture.scene.camera.mosaic = pixelBlockSize * (1 + clampedHUDMetric(pixelBlockGrowth ?? 8)) / side
            }
            return WindowProxyLook(transition: pixels, layer: layer)
        case .dissolve:
            let grains = PictureTransition<FlatGeometry>.linearWipe.with { picture in
                (picture.scene.wipe.roughness, picture.scene.wipe.grain, picture.scene.fronts.0.duration) = (1, grain ?? 1 / 24, softened)
            }
            return WindowProxyLook(transition: grains, way: .handedOver, layer: layer)
        case .wipe:
            let wipe = PictureTransition<FlatGeometry>.linearWipe.with { picture in (picture.scene.wipe.angle, picture.scene.fronts.0.duration) = (heading, softened) }
            return WindowProxyLook(transition: wipe, way: .handedOver, layer: layer)
        case .circle:
            let circle = PictureTransition<FlatGeometry>.irisWipe.with { picture in (picture.scene.wipe.inverted, picture.scene.fronts.0.duration) = (1, softened) }
            return WindowProxyLook(transition: circle, way: .handedOver, layer: layer)
        case .burn:
            let burn = PictureTransition<FlatGeometry>.burn.with { picture in
                let (width, ember, light) = (burnEmberWidth, picture.scene.fronts.1, burnColor.linearRGBA(.displayP3))
                let gain: Float = light.w * (1 + hdrBoost) * ember.emission.max()
                let glow: SIMD4<Float> = light * gain
                (picture.scene.wipe.angle, picture.scene.wipe.roughness) = (heading + .pi, 1 - min(1, clampedHUDMetric(pattern.burnDirectionalShare)))
                picture.scene.wipe.grain = grain.map { grain in grain * picture.scene.frame.side } ?? picture.scene.wipe.grain
                picture.scene.fronts.0.ahead = softness
                picture.scene.fronts.1.emission = width > 0 ? SIMD4(glow.x, glow.y, glow.z, ember.emission.w) : .zero
                (picture.scene.fronts.1.ahead, picture.scene.fronts.1.behind, picture.scene.fronts.1.relief) = (ember.ahead * width, ember.behind * width, width > 0 ? ember.relief : 0)
            }
            return WindowProxyLook(transition: burn, way: .handedOver, layer: layer)
        }
    }

    private func handle(on travel: WindowTravel) -> LayerStyle {
        let isUpright = travel.edge == .leading || travel.edge == .trailing
        let length = Double(isUpright ? travel.from.height : travel.from.width)
        let reach = min(2 * Double(edgePeekExtent), length / 2)
        var line = effect_layer_line.solid
        (line.wave.turns, line.wave.offset, line.wave.pulse) = (SIMD4(0, 0, 0, 1), 0.5, effect_periodic_pulse(rise: 1, hold: 0, fall: 0))
        line.opacity = SIMD2(0, 1)
        line.part = OverlayOutline(size: travel.from.size, radii: travel.cornerRadii).part(of: travel.edge, over: (length / 2 - reach)...(length / 2 + reach))
        return .stroke(RegionLine(line, thickness: CGFloat(edgePeekExtent), side: -1), color: .stated(Color(cgColor: burnColor.cgColor)), opacity: 0.45)
    }
}
