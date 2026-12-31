internal import Algorithms
internal import AppKit
public import Color
internal import Concurrency
internal import Containers
public import CoreGraphics
public import Desktop
public import Effects
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Observation
internal import Rendering
internal import ShadingLayout
public import SwiftUI
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TRAVEL]

@MemberwiseInit(.public) public struct WindowTravel: Equatable, Sendable {
    public var from: CGRect
    public var to: CGRect
    public var cornerRadii: BezelRadii = .zero
    public var vanishes = false

    public var edge: SwiftUI.Edge {
        let right: CGFloat = (to.midX - from.midX) / max(from.width, 1)
        let down: CGFloat = (to.midY - from.midY) / max(from.height, 1)
        return abs(right) > abs(down) ? right > 0 ? .trailing : .leading : down >= 0 ? .bottom : .top
    }

    public func frame(at progress: Double) -> CGRect { from.interpolated(to: to, at: progress) }
}

extension WindowTravel {
    func groups(
        showing picture: (any MTLTexture)?, arriving: (any MTLTexture)? = nil, at progress: Double, as mode: WindowProxyMode, _ style: WindowProxyStyle, appearance: OverlayAppearance = .standard,
        opacity: Double = 1, moves: Bool = true
    ) -> [RegionGroup] {
        let share = progress.isFinite ? min(max(progress, 0), 1) : 1
        let drawn = appearance.proxy(self, mode, style)
        let shown = { (picture: any MTLTexture) in RegionPicture.picture(.texture(picture)) }
        let (first, second) = (picture.map(shown), (arriving ?? picture).map(shown))
        let window = { (frame: CGRect, picture: RegionPicture?, opacity: Double) in
            RegionGroup(effect_layer_region(frame, radii: cornerRadii.rectangle), layer: drawn.layer, picture: picture, opacity: opacity)
        }
        let margin = self.margin(appearance: appearance, as: mode, style)
        let dressed = { (frame: CGRect, picture: RegionPicture) in RegionPicture.sheet([window(CGRect(x: margin, y: margin, width: frame.width, height: frame.height), picture, 1)]) }
        let changing = { (frame: CGRect, transition: any PairedTransition, leaving: RegionPicture, arriving: RegionPicture?) in
            RegionGroup(frame: frame.insetBy(dx: -margin, dy: -margin), picture: .change(transition, from: leaving, to: arriving, progress: share), opacity: opacity)
        }
        let leaves: Bool = share < 0.5
        switch (moves && share > 0 && share < 1, drawn.transition, drawn.way, first, second) {
        case (false, _, _, _, _):
            let (frame, picture) = leaves ? (from, first) : (to, second)
            return vanishes && !leaves ? [] : [window(frame, picture, opacity * abs(1 - 2 * share))]
        case (true, let transition?, .handedOver, let first?, let second?):
            let (gone, come) = (changing(from, transition, dressed(from, first), nil), changing(to, transition, .sheet([]), dressed(to, second)))
            return vanishes ? [gone] : [gone, come]
        case (true, .some, .carried, let first?, _):
            let canvas = self.canvas(margin: margin)
            let placed = grown(by: margin).offset(by: CGSize(width: -canvas.minX, height: -canvas.minY))
            return appearance.proxy(placed, mode, style).transition.map { transition in
                [RegionGroup(frame: canvas, picture: .change(transition, from: dressed(from, first), progress: share, within: placed.from), opacity: opacity)]
            } ?? []
        case (true, let transition?, .moving, let first?, _) where vanishes: return [changing(frame(at: share), transition, dressed(frame(at: share), first), nil)]
        case (true, let transition?, _, let first?, let second?): return [window(frame(at: share), .change(transition, from: first, to: second, progress: share), opacity)]
        case (true, _, _, _, _):
            let (shown, seen): (RegionPicture?, Double) = (arriving == nil || leaves ? first : second, vanishes ? 1 - share : 1)
            return [window(frame(at: share), shown, opacity * seen)]
        }
    }

    fileprivate func margin(appearance: OverlayAppearance, as mode: WindowProxyMode, _ style: WindowProxyStyle) -> CGFloat {
        let widest = effect_layer_region(CGRect(x: 0, y: 0, width: max(from.width, to.width, 1), height: max(from.height, to.height, 1)), radii: cornerRadii.rectangle)
        return max(RegionGroup(widest, layer: appearance.proxy(self, mode, style).layer).spread(), CGFloat(style.shadowPad))
    }

    fileprivate func grown(by margin: CGFloat) -> Self {
        let scale = CGSize(width: to.width / max(from.width, 1), height: to.height / max(from.height, 1))
        return Self(from: from.insetBy(dx: -margin, dy: -margin), to: to.insetBy(dx: -margin * scale.width, dy: -margin * scale.height), cornerRadii: cornerRadii, vanishes: vanishes)
    }

    fileprivate func canvas(margin: CGFloat) -> CGRect {
        let whole = grown(by: margin)
        return whole.from.union(whole.to).union(to.insetBy(dx: -margin, dy: -margin))
    }

    fileprivate func offset(by distance: CGSize) -> Self {
        Self(from: from.offsetBy(dx: distance.width, dy: distance.height), to: to.offsetBy(dx: distance.width, dy: distance.height), cornerRadii: cornerRadii, vanishes: vanishes)
    }
}

struct WindowMove: Identifiable, Equatable, Sendable {
    let window: WindowSnapshot
    let to: CGRect

    var id: CGWindowID { window.id.rawValue }
    var from: CGRect { window.frame }
    var original: HiddenWindowRecord { HiddenWindowRecord(id: id, pid: window.pid, alpha: window.opacity, process: window.process, connection: window.ownerConnection) }

    func transform(at progress: Float, from current: CGRect) -> CGAffineTransform {
        let shown = travel(in: .zero).frame(at: progress.isFinite ? min(max(Double(progress), 0), 1) : 1)
        return CGAffineTransform(translationX: shown.midX - current.midX, y: shown.midY - current.midY).scaledBy(
            x: max(shown.width, 1) / max(current.width, 1), y: max(shown.height, 1) / max(current.height, 1))
    }

    func travel(in canvas: CGRect) -> WindowTravel {
        WindowTravel(from: from.offsetBy(dx: -canvas.minX, dy: -canvas.minY), to: to.offsetBy(dx: -canvas.minX, dy: -canvas.minY), cornerRadii: window.cornerRadii)
    }
}

// --- [STYLE]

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

@MemberwiseInit(.public) public struct WindowProxyAppearance: Sendable {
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

extension WindowProxyStyle {
    public func defaultLayers(of travel: WindowTravel, as mode: WindowProxyMode) -> WindowProxyAppearance {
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
        case .card, .edgePeek: return WindowProxyAppearance(layer: layer)
        case .genie:
            let timing = genieTiming ?? GenieTiming()
            let limits = { (range: ClosedRange<Float>) in min(1, clampedHUDMetric(range.lowerBound))...min(1, clampedHUDMetric(range.upperBound)) }
            let genie = GenieTransition(
                target: travel.to, edge: travel.edge, near: limits(timing.near), far: limits(timing.far), fade: travel.vanishes ? min(1, clampedHUDMetric(timing.fadeStart))...1 : 0...0,
                kept: travel.vanishes ? 0 : 1)
            return WindowProxyAppearance(transition: genie, way: .carried, layer: layer)
        case .pixelate:
            let pixels = PictureTransition<FlatGeometry>.pixelate.with { picture in picture.scene.camera.mosaic = pixelBlockSize * (1 + clampedHUDMetric(pixelBlockGrowth ?? 8)) / side }
            return WindowProxyAppearance(transition: pixels, layer: layer)
        case .dissolve:
            let grains = PictureTransition<FlatGeometry>.linearWipe.with { picture in
                (picture.scene.wipe.roughness, picture.scene.wipe.grain, picture.scene.fronts.0.duration) = (1, grain ?? 1 / 24, softened)
            }
            return WindowProxyAppearance(transition: grains, way: .handedOver, layer: layer)
        case .wipe:
            let wipe = PictureTransition<FlatGeometry>.linearWipe.with { picture in (picture.scene.wipe.angle, picture.scene.fronts.0.duration) = (heading, softened) }
            return WindowProxyAppearance(transition: wipe, way: .handedOver, layer: layer)
        case .circle:
            let circle = PictureTransition<FlatGeometry>.irisWipe.with { picture in (picture.scene.wipe.inverted, picture.scene.fronts.0.duration) = (1, softened) }
            return WindowProxyAppearance(transition: circle, way: .handedOver, layer: layer)
        case .burn:
            let burn = PictureTransition<FlatGeometry>.burn.with { picture in
                let (width, ember) = (burnEmberWidth, picture.scene.fronts.1)
                let gain: Float = (1 + hdrBoost) * ember.emission.max()
                let glow: SIMD4<Float> = burnColor.linearRGBA(.sRGB, premultiplied: true) * gain
                (picture.scene.wipe.angle, picture.scene.wipe.roughness) = (heading + .pi, 1 - min(1, clampedHUDMetric(pattern.burnDirectionalShare)))
                picture.scene.wipe.grain = grain.map { grain in grain * picture.scene.frame.side } ?? picture.scene.wipe.grain
                picture.scene.fronts.0.ahead = softness
                picture.scene.fronts.1.emission = width > 0 ? SIMD4(glow.x, glow.y, glow.z, ember.emission.w) : .zero
                (picture.scene.fronts.1.ahead, picture.scene.fronts.1.behind, picture.scene.fronts.1.relief) = (ember.ahead * width, ember.behind * width, width > 0 ? ember.relief : 0)
            }
            return WindowProxyAppearance(transition: burn, way: .handedOver, layer: layer)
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

// --- [ANIMATION]

public struct WindowProxy: View {
    @Environment(\.motionPolicy) private var motionPolicy

    private let picture: any MTLTexture
    private let arriving: (any MTLTexture)?
    private let travel: WindowTravel
    private let progress: Double
    private let mode: WindowProxyMode
    private let style: WindowProxyStyle
    private let appearance: OverlayAppearance
    private let onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)?

    public init(
        _ picture: any MTLTexture, arriving: (any MTLTexture)? = nil, from: CGRect, to: CGRect, progress: Double, cornerRadii: BezelRadii = .zero, vanishes: Bool = false,
        mode: WindowProxyMode = .genie, style: WindowProxyStyle = .standard, appearance: OverlayAppearance = .standard,
        onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)? = nil
    ) {
        self.picture = picture
        self.arriving = arriving
        travel = WindowTravel(from: from, to: to, cornerRadii: cornerRadii, vanishes: vanishes)
        self.progress = progress
        self.mode = mode
        self.style = style
        self.appearance = appearance
        self.onPresentation = onPresentation
    }

    public var body: some View {
        RegionSurface(travel.groups(showing: picture, arriving: arriving, at: progress, as: mode, style, appearance: appearance, moves: motionPolicy.permitsMotion), onPresentation: onPresentation)
            .environment(\.layoutDirection, .leftToRight)
    }
}

@MainActor struct ProxyAnimatorOverlay {
    private let animation = ProxyAnimation()
    private let panel: SurfacePanel<ProxyAnimationView>
    private let frame: CGRect

    init?(
        _ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, style: WindowProxyStyle, appearance: OverlayAppearance = .standard,
        captures: [CGWindowID: any MTLTexture], displays: [Desktop.Display], host: PanelHost
    ) {
        let bleed = 2 / (displays.map(\.drawingScale).min() ?? 1)
        let placed = moves.map { move in
            let travel = move.travel(in: .zero)
            let canvas = travel.canvas(margin: travel.margin(appearance: appearance, as: mode, style) + bleed)
            let transforms = displays.filter { display in display.bounds.intersects(canvas) }.compactMap(\.quartzToAppKit)
            return (move: move, canvas: canvas, transform: transforms.allSatisfy { transform in transform == transforms.first } ? transforms.first : nil)
        }
        let transform = placed.firstNonNil(\.transform)
        let shown = placed.filter { part in part.transform == transform }
        switch transform {
        case let transform?:
            let canvas = shown.reduce(CGRect.null) { bounds, part in bounds.union(part.canvas) }
            animation.pictures = shown.map { part in
                let way = appearance.proxy(part.move.travel(in: .zero), mode, style).way
                return ProxyPicture(move: part.move, sample: captures[part.move.id], isReplacing: captures[part.move.id] != nil && (rendering == .shader || way != .moving))
            }
            panel = SurfacePanel(profile: .hudOverlay(), host: host) { [animation] in ProxyAnimationView(animation: animation, canvas: canvas, style: style, appearance: appearance, mode: mode) }
            frame = canvas.applying(transform)
        case nil: return nil
        }
    }

    var presented: Set<UUID> { animation.presented }

    @concurrent nonisolated static func capture(_ moves: [WindowMove], on connection: ServerConnection, displays: [Desktop.Display], pixelBudget: Int?) async -> [CGWindowID: any MTLTexture] {
        let area = moves.reduce(CGFloat.zero) { total, move in total + move.from.width * move.from.height }
        let backing = displays.map { display in display.bounds.width * display.bounds.height * display.drawingScale * display.drawingScale }.max()
        let available: CGFloat = (backing ?? area).rounded(.down)
        let budget: Int128 = pixelBudget.map { pixels in Int128(pixels) } ?? Int128(available)
        switch (budget > 0 && area > 0, CaptureService.sharedQueue) {
        case (true, .success(let queue)):
            let capture = CaptureService(connection: connection, imagingQueue: queue, method: .backingStore, includesChildWindows: false)
            let requests = requests(for: moves, on: displays, sharing: budget, density: (CGFloat(budget) / area).squareRoot())
            let samples = await requests.concurrentMap(maxConcurrent: 4) { request async -> (CGWindowID, any MTLTexture)? in
                let (move, options, pixels) = request
                let texture = await Result { () async throws(WindowServerError) -> (any MTLTexture)? in
                    let image = try await capture.captureWindow(move.id, options: options, ownerPID: move.window.pid)
                    let size: Int128 = Int128(image.image.width) * Int128(image.image.height)
                    let isWhole = image.windowID == move.id && image.bounds == move.from && image.children.isEmpty && size <= pixels
                    let current = try isWhole ? connection.window(id: move.id, reading: []) : nil
                    return current.map { current in move.window.matches(current) && current.bounds == move.from } == true ? try await capture.makeTexture(from: image) : nil
                }
                return (try? texture.get()).flatMap { sample in sample.device === queue.device ? (move.id, sample) : nil }
            }
            return Dictionary(uniqueKeysWithValues: samples.compactMap(\.self))
        default: return [:]
        }
    }

    private nonisolated static func requests(
        for moves: [WindowMove], on displays: [Desktop.Display], sharing budget: Int128, density: CGFloat
    ) -> [(move: WindowMove, options: CaptureOptions, pixels: Int128)] {
        moves.reduce(into: (remaining: budget, requests: [(move: WindowMove, options: CaptureOptions, pixels: Int128)]())) { share, move in
            let scale = displays.display(holding: move.from, preferring: move.window.displayID)?.drawingScale ?? 1
            let cost: (Int) -> Int128 = { side in fittedPixelSize(for: move.from, at: scale, longestSide: side).map { size in Int128(size.width) * Int128(size.height) } ?? .max }
            let desired = Int(exactly: (max(move.from.width, move.from.height) * density).rounded(.down)).map { side in max(1, side) }
            let side = desired.map { desired in (1..<desired + 1).partitioningIndex { side in cost(side) > share.remaining } - 1 } ?? 0
            let pixels = side > 0 ? cost(side) : 0
            share.requests += side > 0 ? [(move, CaptureOptions(scale: scale, longestSide: side), pixels)] : []
            share.remaining -= pixels
        }.requests
    }

    func show(coverageChanged: @escaping @MainActor () -> Void) {
        animation.coverageChanged = coverageChanged
        panel.show(at: .frame(frame))
    }

    func advance(to progress: Double, keeping live: Set<UUID>) {
        animation.progress = progress
        let kept = animation.pictures.filter { picture in picture.move.window.instance.map(live.contains) == true }
        switch kept.count {
        case animation.pictures.count: ()
        case let count:
            animation.pictures = kept
            animation.cover(animation.presented)
            (count == 0 ? panel : nil)?.dismiss(animated: false)
        }
    }

    func dismiss() {
        animation.coverageChanged = nil
        advance(to: 1, keeping: [])
        panel.dismiss(animated: false)
    }
}

private struct ProxyPicture {
    let move: WindowMove
    let sample: (any MTLTexture)?
    let isReplacing: Bool
}

@MainActor @Observable private final class ProxyAnimation {
    var pictures: [ProxyPicture] = []
    var progress: Double = 0

    @ObservationIgnored private(set) var presented: Set<UUID> = []
    @ObservationIgnored var coverageChanged: (@MainActor () -> Void)?

    func receive(_ shown: SurfacePresentation<[RegionGroup]>?, drawing drawn: [(picture: ProxyPicture, groups: Range<Int>)], in canvas: CGRect) {
        let bounds = CGRect(origin: .zero, size: canvas.size)
        let regions: [RegionGroup] = shown?.state ?? []
        let participating = drawn.compactMap { picture, groups -> UUID? in
            let own = regions[groups.clamped(to: regions.indices)]
            let isShown = picture.sample.map { sample in own.contains { group in group.shows(sample, in: bounds) } } == true
            return isShown ? picture.move.window.instance : nil
        }
        cover(shown != nil && shown?.presented == nil ? presented : Set(participating))
    }

    func cover(_ instances: Set<UUID>) {
        let next = instances.intersection(pictures.filter(\.isReplacing).compactMap(\.move.window.instance))
        switch exchange(&presented, with: next) {
        case next: ()
        default: coverageChanged?()
        }
    }
}

private struct ProxyAnimationView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let animation: ProxyAnimation
    let canvas: CGRect
    let style: WindowProxyStyle
    let appearance: OverlayAppearance
    let mode: WindowProxyMode

    var body: some View {
        let drawn = animation.pictures.map { picture in
            let move = picture.move
            return (
                picture: picture,
                groups: move.travel(in: canvas).groups(
                    showing: picture.sample, at: animation.progress, as: mode, style, appearance: appearance, opacity: Double(move.window.opacity), moves: motionPolicy.permitsMotion)
            )
        }
        let ends = drawn.reductions(0) { end, entry in end + entry.groups.count }
        let association = zip(drawn, ends.adjacentPairs()).map { entry, range in (picture: entry.picture, groups: range.0..<range.1) }
        RegionSurface(drawn.flatMap(\.groups), onPresentation: { [weak animation, canvas] shown in animation?.receive(shown, drawing: association, in: canvas) }).environment(
            \.layoutDirection, .leftToRight
        ).allowsHitTesting(false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegionGroup {
    fileprivate func shows(_ sample: any MTLTexture, in canvas: CGRect) -> Bool {
        frame.isFiniteNonEmpty && opacity > 0 && frame.intersects(canvas) && picture?.shows(sample, in: CGRect(origin: .zero, size: frame.size)) == true
    }
}

extension RegionPicture {
    fileprivate func shows(_ sample: any MTLTexture, in canvas: CGRect) -> Bool {
        switch self {
        case .picture(let picture):
            switch picture.source {
            case .texture(let texture): texture === sample
            default: false
            }
        case .sheet(let groups): groups.contains { group in group.shows(sample, in: canvas) }
        case .change(_, let leaving, let arriving, let progress, let carried):
            progress < 1 && leaving.shows(sample, in: CGRect(origin: .zero, size: carried?.size ?? canvas.size)) || progress > 0 && arriving?.shows(sample, in: canvas) == true
        }
    }
}
