internal import Algorithms
internal import AppKit
public import CasePaths
public import Color
internal import Concurrency
internal import Containers
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Desktop
public import Effects
internal import EffectsLayout
internal import Encoding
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

@MemberwiseInit(.public) public struct WindowFrameTransition: Equatable, Sendable {
    public var from: CGRect
    public var to: CGRect
    public var cornerRadii: BezelRadii = .zero
    public var vanishes = false

    public var edge: SwiftUI.Edge {
        let right: CGFloat = (to.midX - from.midX) / max(from.width, 1)
        let down: CGFloat = (to.midY - from.midY) / max(from.height, 1)
        return abs(right) > abs(down) ? right > 0 ? .trailing : .leading : down >= 0 ? .bottom : .top
    }

    public var angle: Angle {
        let (right, down) = (to.midX - from.midX, to.midY - from.midY)
        return right == 0 && down == 0 ? .degrees(90) : Angle(radians: atan2(down, right))
    }

    public func frame(at progress: Double) -> CGRect { from.interpolated(to: to, at: progress) }
}

extension WindowFrameTransition {
    func groups(
        showing picture: (any MTLTexture)?, arriving: (any MTLTexture)? = nil, at progress: Double, as mode: WindowProxyMode, _ style: WindowProxyStyle, appearance: OverlayAppearance = .standard,
        opacity: Double = 1, moves: Bool = true
    ) -> [RegionGroup] { groups(showing: picture, arriving: arriving, at: progress, drawing: prepared(as: mode, style, appearance: appearance), opacity: opacity, moves: moves) }

    fileprivate func groups(
        showing picture: (any MTLTexture)?, arriving: (any MTLTexture)? = nil, at progress: Double, drawing: (body: WindowProxyAppearance, margin: CGFloat), opacity: Double, moves: Bool
    ) -> [RegionGroup] {
        let share = progress.clamped(to: 0...1, fallback: 1)
        let (drawn, margin) = drawing
        let shown = { (picture: any MTLTexture) in RegionPicture.picture(.texture(picture)) }
        let (first, second) = (picture.map(shown), (arriving ?? picture).map(shown))
        let window = { (frame: CGRect, picture: RegionPicture?, opacity: Double) in
            RegionGroup(effect_layer_region(frame, radii: cornerRadii.rectangle), layer: drawn.layer, picture: picture, opacity: opacity)
        }
        let layeredPicture = { (frame: CGRect, picture: RegionPicture) in RegionPicture.sheet([window(CGRect(x: margin, y: margin, width: frame.width, height: frame.height), picture, 1)]) }
        let changing = { (frame: CGRect, transition: any PairedTransition, leaving: RegionPicture, arriving: RegionPicture?) in
            RegionGroup(frame: frame.insetBy(dx: -margin, dy: -margin), picture: .change(transition, from: leaving, to: arriving, progress: share), opacity: opacity)
        }
        let isFirstHalf = share < 0.5
        let frame = frame(at: share)
        switch (moves && share > 0 && share < 1 ? drawn.effect : nil, first, second) {
        case (nil, _, _):
            let (frame, picture) = isFirstHalf ? (from, first) : (to, second)
            return vanishes && !isFirstHalf ? [] : [window(frame, picture, opacity * abs(1 - 2 * share))]
        case (.crossfade(let transition)?, let first?, let second?):
            let (disappearing, appearing) = (changing(from, transition, layeredPicture(from, first), nil), changing(to, transition, .sheet([]), layeredPicture(to, second)))
            return vanishes ? [disappearing] : [disappearing, appearing]
        case (.attached(let transition)?, let first?, _):
            let canvas = canvas(margin: margin)
            let source = from.insetBy(dx: -margin, dy: -margin).offsetBy(dx: -canvas.minX, dy: -canvas.minY)
            return [RegionGroup(frame: canvas, picture: .change(transition, from: layeredPicture(from, first), progress: share, within: source), opacity: opacity)]
        case (.interpolated(let transition)?, let first?, _) where vanishes: return [changing(frame, transition, layeredPicture(frame, first), nil)]
        case (.interpolated(let transition)?, let first?, let second?): return [window(frame, .change(transition, from: first, to: second, progress: share), opacity)]
        case (.plain?, _, _), (.interpolated?, _, _), (.crossfade?, _, _), (.attached?, _, _):
            let (shown, opacityFactor): (RegionPicture?, Double) = (arriving == nil || isFirstHalf ? first : second, vanishes ? 1 - share : 1)
            return [window(frame, shown, opacity * opacityFactor)]
        }
    }

    fileprivate func prepared(as mode: WindowProxyMode, _ style: WindowProxyStyle, appearance: OverlayAppearance) -> (body: WindowProxyAppearance, margin: CGFloat) {
        var body = appearance.proxy(self, mode, style)
        let widest = effect_layer_region(CGRect(x: 0, y: 0, width: max(from.width, to.width, 1), height: max(from.height, to.height, 1)), radii: cornerRadii.rectangle)
        let margin = max(RegionGroup(widest, layer: body.layer).spread(), CGFloat(style.shadowPadding))
        let canvas = canvas(margin: margin)
        let local = expanded(by: margin).offset(by: CGSize(width: -canvas.minX, height: -canvas.minY))
        body.effect = body.effect.is(\.attached) ? appearance.proxy(local, mode, style).effect : body.effect
        return (body, margin)
    }

    fileprivate func expanded(by margin: CGFloat) -> Self {
        let scale = CGSize(width: to.width / max(from.width, 1), height: to.height / max(from.height, 1))
        return Self(from: from.insetBy(dx: -margin, dy: -margin), to: to.insetBy(dx: -margin * scale.width, dy: -margin * scale.height), cornerRadii: cornerRadii, vanishes: vanishes)
    }

    fileprivate func canvas(margin: CGFloat) -> CGRect {
        let expandedFrames = expanded(by: margin)
        return expandedFrames.from.union(expandedFrames.to).union(to.insetBy(dx: -margin, dy: -margin))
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
        let shown = travel(in: .zero).frame(at: Double(progress.clamped(to: 0...1, fallback: 1)))
        return CGAffineTransform(translationX: shown.midX - current.midX, y: shown.midY - current.midY).scaledBy(
            x: max(shown.width, 1) / max(current.width, 1), y: max(shown.height, 1) / max(current.height, 1))
    }

    func travel(in canvas: CGRect) -> WindowFrameTransition {
        WindowFrameTransition(from: from.offsetBy(dx: -canvas.minX, dy: -canvas.minY), to: to.offsetBy(dx: -canvas.minX, dy: -canvas.minY), cornerRadii: window.cornerRadii)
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
    case edgeMargin
}

@MemberwiseInit(.public) public struct WindowProxyAppearance: Sendable {
    @CasePathable public enum Effect: Sendable {
        case plain
        case interpolated(any PairedTransition)
        case crossfade(any PairedTransition)
        case attached(any PairedTransition)

        var isReplacing: Bool {
            switch self {
            case .plain, .interpolated: false
            case .crossfade, .attached: true
            }
        }
    }

    public var effect: Effect = .plain
    public var layer: LayerBody = LayerBody(surface: nil)
}

@DefaultedCodable @MemberwiseInit(.public) public struct WindowProxyStyle: Equatable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct GenieTiming: Equatable, Sendable {
        public var near: ClosedRange<Float> = 0...0.55
        public var far: ClosedRange<Float> = 0.35...1
        public var fadeStart: Float = 0.85
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct RevealPattern: Equatable, Sendable {
        public var grainSize: Float = 0
        public var burnDirectionality: Float = 0.35
    }

    public static let standard = Self()

    public var rimColor: PerceptualColor = .init(gamut: .displayP3, linear: SIMD3(1, 1, 1), alpha: 0.35)
    public var shadowColor: PerceptualColor = .init(gamut: .displayP3, linear: .zero, alpha: 0.28)
    public var burnColor: PerceptualColor = .init(gamut: .displayP3, linear: SIMD3(1, 0.48, 0.14), alpha: 0.92)
    public var shadowFeather: Float = 8
    public var rimWidth: Float = 1.5
    public var hdrBoost: Float = 0.15
    public var burnEdgeWidth: Float = 1.5
    public var shadowOffset: SIMD2<Float> = SIMD2(0, 2)
    public var pixelBlockSize: Float = 6
    public var edgeMarginExtent: Float = 12
    public var edgeMarginOpacity: Float = 0.45
    public var edgeMarginColor: PerceptualColor? = nil
    public var feather: Float = 0.18
    public var shadowPadding: Float = 12
    public var genieTiming: GenieTiming = .init()
    public var revealPattern: RevealPattern = .init()
    public var pixelBlockGrowth: Float = 8
    public var dissolveGrain: Float = 1 / 24
    public var headingDegrees: Double? = nil
    public var irisCenter: CGPoint = CGPoint(x: 0.5, y: 0.5)
    public var opensIris = false
    public var maximumConcurrentCaptures: Int? = 4

    mutating func clamp() {
        (shadowFeather, rimWidth, hdrBoost, burnEdgeWidth, edgeMarginExtent, feather, shadowPadding) = clampedHUDMetrics(
            shadowFeather, rimWidth, hdrBoost, burnEdgeWidth, edgeMarginExtent, feather, shadowPadding)
        maximumConcurrentCaptures = maximumConcurrentCaptures.map { max(1, $0) }
        pixelBlockSize = pixelBlockSize.clamped(to: 1 ... .greatestFiniteMagnitude, fallback: Self.standard.pixelBlockSize)
        pixelBlockGrowth = pixelBlockGrowth.clamped(fallback: Self.standard.pixelBlockGrowth)
        dissolveGrain = dissolveGrain.isFinite && dissolveGrain > 0 ? dissolveGrain : Self.standard.dissolveGrain
        headingDegrees = headingDegrees.flatMap { degrees in degrees.isFinite ? degrees : nil }
        irisCenter = irisCenter.isFinite ? irisCenter : Self.standard.irisCenter
        edgeMarginOpacity = edgeMarginOpacity.clamped(to: 0...1, fallback: Self.standard.edgeMarginOpacity)
        shadowOffset = SIMD2(shadowOffset.x.isFinite ? shadowOffset.x : Self.standard.shadowOffset.x, shadowOffset.y.isFinite ? shadowOffset.y : Self.standard.shadowOffset.y)
    }
}

extension WindowProxyStyle {
    public func defaultLayers(of travel: WindowFrameTransition, as mode: WindowProxyMode) -> WindowProxyAppearance {
        let shadow = LayerStyle.shadow(
            EffectColor(shadowColor), radius: CGFloat(effect_layer_style_deviations) * CGFloat(shadowFeather), offset: CGSize(width: CGFloat(shadowOffset.x), height: CGFloat(shadowOffset.y)),
            opacity: 1
        ).cutOut
        let rim = LayerStyle.stroke(RegionLine(thickness: CGFloat(rimWidth), side: -1), color: EffectColor(rimColor))
        let styles: [LayerStyle?] = [shadowColor.alpha > 0 ? shadow : nil, rimWidth > 0 && rimColor.alpha > 0 ? rim : nil, mode == .edgeMargin ? handle(on: travel) : nil]
        let layer = LayerBody(surface: nil, styles: styles.compactMap(\.self))
        let (pattern, softness) = (revealPattern, feather.clamped(fallback: 0))
        let side = Float(max(1, min(travel.from.width, travel.from.height)))
        let softened = softness / (0.5 + softness)
        let grain = pattern.grainSize.isFinite && pattern.grainSize > 0 ? pattern.grainSize / side : nil
        let heading = Float((headingDegrees.map(Angle.init(degrees:)) ?? travel.angle).radians)
        switch mode {
        case .card, .edgeMargin: return WindowProxyAppearance(layer: layer)
        case .genie:
            let timing = genieTiming
            let limits = { (range: ClosedRange<Float>) in range.lowerBound.clamped(to: 0...1, fallback: 0)...range.upperBound.clamped(to: 0...1, fallback: 1) }
            let genie = GenieTransition(
                target: travel.to, edge: travel.edge, near: limits(timing.near), far: limits(timing.far),
                fade: travel.vanishes ? timing.fadeStart.clamped(to: 0...1, fallback: GenieTiming().fadeStart)...1 : 0...0, kept: travel.vanishes ? 0 : 1)
            return WindowProxyAppearance(effect: .attached(genie), layer: layer)
        case .pixelate:
            let pixels = PictureTransition<FlatGeometry>.pixelate.with { picture in picture.scene.camera.mosaic = pixelBlockSize * (1 + pixelBlockGrowth) / side }
            return WindowProxyAppearance(effect: .interpolated(pixels), layer: layer)
        case .dissolve:
            let grains = PictureTransition<FlatGeometry>.linearWipe.with { picture in
                (picture.scene.wipe.roughness, picture.scene.wipe.grain, picture.scene.fronts.0.duration) = (1, grain ?? dissolveGrain, softened)
            }
            return WindowProxyAppearance(effect: .crossfade(grains), layer: layer)
        case .wipe:
            let wipe = PictureTransition<FlatGeometry>.linearWipe.with { picture in (picture.scene.wipe.angle, picture.scene.fronts.0.duration) = (heading, softened) }
            return WindowProxyAppearance(effect: .crossfade(wipe), layer: layer)
        case .circle:
            let circle = PictureTransition<FlatGeometry>.irisWipe.with { picture in
                (picture.scene.wipe.center, picture.scene.wipe.inverted, picture.scene.fronts.0.duration) = (SIMD2(Float(irisCenter.x), Float(irisCenter.y)), opensIris ? 0 : 1, softened)
            }
            return WindowProxyAppearance(effect: .crossfade(circle), layer: layer)
        case .burn:
            let burn = PictureTransition<FlatGeometry>.burn.with { picture in
                let (width, ember) = (burnEdgeWidth, picture.scene.fronts.1)
                let gain: Float = (1 + hdrBoost) * ember.emission.max()
                let glow: SIMD4<Float> = burnColor.linearRGBA(.sRGB, premultiplied: true) * gain
                (picture.scene.wipe.angle, picture.scene.wipe.roughness) = (heading + .pi, 1 - pattern.burnDirectionality.clamped(to: 0...1, fallback: RevealPattern().burnDirectionality))
                picture.scene.wipe.grain = grain.map { grain in grain * picture.scene.frame.side } ?? picture.scene.wipe.grain
                picture.scene.fronts.0.ahead = softness
                picture.scene.fronts.1.emission = width > 0 ? SIMD4(glow.x, glow.y, glow.z, ember.emission.w) : .zero
                (picture.scene.fronts.1.ahead, picture.scene.fronts.1.behind, picture.scene.fronts.1.relief) = (ember.ahead * width, ember.behind * width, width > 0 ? ember.relief : 0)
            }
            return WindowProxyAppearance(effect: .crossfade(burn), layer: layer)
        }
    }

    private func handle(on travel: WindowFrameTransition) -> LayerStyle {
        let isUpright = travel.edge == .leading || travel.edge == .trailing
        let length = Double(isUpright ? travel.from.height : travel.from.width)
        let reach = min(2 * Double(edgeMarginExtent), length / 2)
        var line = effect_layer_line.solid
        (line.wave.turns, line.wave.offset, line.wave.pulse) = (SIMD4(0, 0, 0, 1), 0.5, effect_periodic_pulse(rise: 1, hold: 0, fall: 0))
        line.opacity = SIMD2(0, 1)
        line.part = OverlayOutline(size: travel.from.size, radii: travel.cornerRadii).part(of: travel.edge, over: (length / 2 - reach)...(length / 2 + reach))
        return .stroke(RegionLine(line, thickness: CGFloat(edgeMarginExtent), side: -1), color: EffectColor(edgeMarginColor ?? burnColor), opacity: edgeMarginOpacity)
    }
}

// --- [ANIMATION]

public struct WindowProxy: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    private let picture: any MTLTexture
    private let arriving: (any MTLTexture)?
    private let travel: WindowFrameTransition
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
        (self.picture, self.arriving, self.progress, self.mode) = (picture, arriving, progress, mode)
        travel = WindowFrameTransition(from: from, to: to, cornerRadii: cornerRadii, vanishes: vanishes)
        var resolved = style
        resolved.clamp()
        (self.style, self.appearance, self.onPresentation) = (resolved, appearance, onPresentation)
    }

    public var body: some View {
        RegionSurface(travel.groups(showing: picture, arriving: arriving, at: progress, as: mode, style, appearance: appearance, moves: motionPolicy.permitsMotion), onPresentation: onPresentation)
            .environment(\.layoutDirection, .leftToRight).environment(\.theme, appearance.theme ?? theme)
    }
}

@MainActor struct WindowTransitionOverlay {
    private let animation = ProxyAnimation()
    private let panel: SurfacePanel<ProxyAnimationView>
    private let frame: CGRect
    private let reference: Desktop.Display

    init?(
        _ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, style: WindowProxyStyle, appearance: OverlayAppearance = .standard,
        captures: [CGWindowID: any MTLTexture], displays: [Desktop.Display], host: PanelHost
    ) {
        let bleed = appearance.overscan(pixelLength: 1 / (displays.lazy.map(\.effectiveScale).min() ?? 1))
        let placed = moves.map { move in
            let travel = move.travel(in: .zero)
            let drawing = travel.prepared(as: mode, style, appearance: appearance)
            let canvas = travel.canvas(margin: drawing.margin + bleed)
            return (canvas: canvas, move: move, drawing: drawing)
        }
        let canvas = placed.reduce(CGRect.null) { bounds, part in bounds.union(part.canvas) }
        let covered = displays.filter { $0.bounds.intersects(canvas) }
        let primary = covered.display(holding: canvas)
        switch (primary, primary?.placement(of: canvas)) {
        case (let display?, let placement?) where covered.allSatisfy({ $0.quartzToAppKit == display.quartzToAppKit && $0.configuration.isCurrentAttachment }):
            animation.displays = covered
            animation.pictures = placed.map { _, move, drawing in
                let sample = captures[move.id]
                return ProxyPicture(
                    instance: move.window.instance, travel: move.travel(in: placement.quartz), opacity: Double(move.window.opacity), sample: sample, drawing: drawing,
                    isReplacing: sample != nil && (rendering == .shader || drawing.body.effect.isReplacing))
            }
            reference = display
            panel = SurfacePanel(profile: .hudOverlay(), theme: appearance.theme ?? .system, host: host) { [animation] in ProxyAnimationView(animation: animation) }
            frame = placement.appKit
        default: return nil
        }
    }

    var presented: Set<UUID> { animation.presented }

    @concurrent nonisolated static func capture(
        _ moves: [WindowMove], on connection: ServerConnection, displays: [Desktop.Display], pixelBudget: Int?, maxConcurrent: Int?
    ) async -> [CGWindowID: any MTLTexture] {
        let moves = moves.filter { $0.from.isFiniteNonEmpty }
        let area = moves.reduce(CGFloat.zero) { total, move in total + move.from.width * move.from.height }
        let backing = displays.lazy.filter { !$0.isRetired }.map { display in
            let scale = CGFloat(display.effectiveScale)
            return display.bounds.width * display.bounds.height * scale * scale
        }.max()
        let available: CGFloat = (backing ?? area).rounded(.down)
        let budget = pixelBudget.map { pixels in Int128(pixels) } ?? Int128(exactly: available) ?? 0
        let demand = budget > 0 && area.isFinite && area > 0 ? requests(for: moves, on: displays, sharing: budget, density: (CGFloat(budget) / area).squareRoot()) : []
        switch demand.first.flatMap({ _ in try? CaptureService.sharedQueue.get() }) {
        case let queue?:
            let capture = CaptureService(connection: connection, imagingQueue: queue, method: .backingStore, includesChildWindows: false)
            let samples = await demand.concurrentMap(maxConcurrent: maxConcurrent) { request async -> (CGWindowID, any MTLTexture)? in
                let (move, options, pixels) = request
                let path = move.from.union(move.to)
                let covered = displays.filter { display in display.bounds.intersects(path) }
                func confirm() throws(WindowServerError) {
                    try WindowServerError.checkCancellation()
                    try WindowServerError.require(!covered.isEmpty && covered.allSatisfy(\.configuration.isCurrentAttachment), .cancelled)
                    let current = try WindowServerSession.confirm(move.window, in: connection.window(id: move.id, reading: []))
                    try WindowServerError.require(current.bounds == move.from && current.alpha == move.window.opacity, .cancelled)
                }
                do throws(WindowServerError) {
                    try confirm()
                    let image = try await capture.captureWindow(move.id, options: options, ownerPID: move.window.pid)
                    let size: Int128 = Int128(image.image.width) * Int128(image.image.height)
                    try WindowServerError.require(image.windowID == move.id && image.bounds == move.from && image.children.isEmpty && size <= pixels, .refused)
                    try confirm()
                    let sample = try await capture.makeTexture(from: CIImage(cgImage: image.image))
                    try confirm()
                    return sample.device === queue.device ? (move.id, sample) : nil
                } catch { return nil }
            }
            return Dictionary(uniqueKeysWithValues: samples.compactMap(\.self))
        case nil: return [:]
        }
    }

    nonisolated static func requests(for moves: [WindowMove], on displays: [Desktop.Display], sharing budget: Int128, density: CGFloat) -> [(move: WindowMove, options: CaptureOptions, pixels: Int128)]
    {
        let initial: (remaining: Int128, request: (move: WindowMove, options: CaptureOptions, pixels: Int128)?) = (budget, nil)
        return moves.lazy.reductions(initial) { share, move in
            let scale: CGFloat = displays.display(holding: move.from, preferring: move.window.displayID).map { CGFloat($0.effectiveScale) } ?? 1
            let cost: (Int) -> Int128 = { side in fittedPixelSize(for: move.from, at: scale, longestSide: side).map { size in Int128(size.width) * Int128(size.height) } ?? .max }
            let desired = Int(exactly: max(1, (max(move.from.width, move.from.height) * density).rounded(.down))) ?? 0
            let full = desired > 0 ? cost(desired) : 0
            let side = full <= share.remaining ? desired : (0..<desired).partitioningIndex { index in cost(index + 1) > share.remaining }
            let pixels = side == desired ? full : side > 0 ? cost(side) : 0
            return (share.remaining - pixels, side > 0 ? (move, CaptureOptions(scale: scale, longestSide: side), pixels) : nil)
        }.compactMap(\.request)
    }

    func show(coverageChanged: @escaping @MainActor () -> Void) {
        let isPlaced = panel.place(on: animation.isCurrent ? reference : nil, at: .frame(frame)) != nil
        animation.report(to: isPlaced ? coverageChanged : nil)
    }

    func advance(to progress: Double, keeping live: Set<UUID>) { animation.advance(to: progress, keeping: animation.isCurrent ? live : []) }

    func dismiss() {
        animation.report(to: nil)
        panel.dismiss(animated: false)
    }
}

private struct ProxyPicture {
    let instance: UUID?
    let travel: WindowFrameTransition
    let opacity: Double
    let sample: (any MTLTexture)?
    let drawing: (body: WindowProxyAppearance, margin: CGFloat)
    let isReplacing: Bool
}

@MainActor @Observable private final class ProxyAnimation {
    var pictures: [ProxyPicture] = []
    var progress: Double = 0
    @ObservationIgnored var displays: [Desktop.Display] = []
    var isCurrent: Bool { !pictures.isEmpty && displays.allSatisfy(\.configuration.isCurrentAttachment) }

    @ObservationIgnored private(set) var presented: Set<UUID> = []
    @ObservationIgnored private var coverageChanged: (@MainActor () -> Void)?

    func report(to coverageChanged: (@MainActor () -> Void)?) {
        self.coverageChanged = coverageChanged
        pictures = coverageChanged == nil ? [] : pictures
        presented = []
    }

    func advance(to progress: Double, keeping live: Set<UUID>) {
        self.progress = progress
        pictures.removeAll { picture in picture.instance.map(live.contains) != true }
        presented = replaced(among: presented)
    }

    private func replaced(among instances: Set<UUID>) -> Set<UUID> { instances.intersection(pictures.lazy.filter(\.isReplacing).compactMap(\.instance)) }

    func receive(_ shown: SurfacePresentation<[RegionGroup]>?, drawing drawn: [(picture: ProxyPicture, groups: Range<Int>)]) {
        let next: Set<UUID> =
            switch shown {
            case .some where !isCurrent, nil: []
            case let shown? where shown.presented == nil: presented
            case let shown?:
                Set(
                    drawn.lazy.compactMap { picture, groups -> UUID? in
                        let own = shown.state[groups.clamped(to: shown.state.indices)]
                        let visible = picture.sample.map { sample in own.contains { group in group.shows(sample, in: shown.frame.bounds) } } == true
                        return visible ? picture.instance : nil
                    })
            }
        switch replaced(among: next) {
        case presented: return
        case let covered:
            presented = covered
            coverageChanged?()
        }
    }
}

private struct ProxyAnimationView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let animation: ProxyAnimation

    var body: some View {
        let drawn = animation.pictures.map { picture in
            let groups = picture.travel.groups(showing: picture.sample, at: animation.progress, drawing: picture.drawing, opacity: picture.opacity, moves: motionPolicy.permitsMotion)
            return (picture: picture, groups: groups)
        }
        let ends = drawn.reductions(0) { end, entry in end + entry.groups.count }
        let association = zip(drawn, ends.adjacentPairs()).compactMap { entry, range in entry.picture.isReplacing ? (picture: entry.picture, groups: range.0..<range.1) : nil }
        RegionSurface(drawn.flatMap(\.groups), onPresentation: { [weak animation] shown in animation?.receive(shown, drawing: association) }).environment(\.layoutDirection, .leftToRight)
            .allowsHitTesting(false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegionGroup {
    fileprivate func shows(_ sample: any MTLTexture, in canvas: CGRect) -> Bool {
        let visible = frame.intersection(canvas)
        return frame.isFiniteNonEmpty && opacity.isFinite && opacity > 0 && visible.isFiniteNonEmpty && picture?.shows(sample, in: visible.offsetBy(dx: -frame.minX, dy: -frame.minY)) == true
    }
}

extension RegionPicture {
    fileprivate func shows(_ sample: any MTLTexture, in canvas: CGRect) -> Bool {
        switch self {
        case .picture(let picture):
            return switch picture.source {
            case .texture(let texture): texture === sample
            default: false
            }
        case .sheet(let groups): return groups.contains { group in group.shows(sample, in: canvas) }
        case .change(_, let leaving, let arriving, let progress, let carried):
            let source = carried.map { frame in frame.intersection(canvas).offsetBy(dx: -frame.minX, dy: -frame.minY) } ?? canvas
            return progress < 1 && source.isFiniteNonEmpty && leaving.shows(sample, in: source) || progress > 0 && arriving?.shows(sample, in: canvas) == true
        }
    }
}
