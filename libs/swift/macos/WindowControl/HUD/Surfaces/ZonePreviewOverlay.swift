internal import Algorithms
public import AppKit
public import Desktop
public import Effects
public import Foundation
public import Interface
internal import MemberwiseInit
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum ZonePart: Equatable, Sendable {
    public enum State: Hashable, Sendable {
        case resting
        case active
        case spanned
    }

    case zone(Int, State)
    case drop(Direction?, isChosen: Bool)
}

@MemberwiseInit(.public) public struct OverlayLooks: Sendable {
    public static let standard = Self()

    public var zone: @Sendable (ZonePart, ZonePreviewConfiguration) -> [RegionStyle] = { part, configuration in configuration.standardLook(of: part) }
    public var menu: @Sendable (RadialMenuPart, RadialMenuConfiguration) -> [RegionStyle] = { part, configuration in configuration.standardLook(of: part) }
}

public enum ZonePreviewOrigin: Codable, Equatable, Sendable {
    case cursor(CGPoint? = nil)
    case windowFrame(CGRect)
    case targetWindow
    case targetCenter

    func frame(for target: CGRect, cursor: CGPoint?, windowFrame: CGRect? = nil, halfExtent: CGFloat? = nil) -> CGRect {
        let center = CGPoint(x: target.midX, y: target.midY)
        func seed(at point: CGPoint, radius: CGFloat) -> CGRect { CGRect(origin: point, size: .zero).insetBy(dx: -radius, dy: -radius) }
        return switch self {
        case .cursor(let point): seed(at: point ?? cursor ?? center, radius: halfExtent ?? 1)
        case .windowFrame(let frame): frame
        case .targetWindow, .targetCenter: (self == .targetWindow ? windowFrame : nil) ?? seed(at: center, radius: halfExtent ?? 2)
        }
    }
}

public enum ZonePreviewCurve: Codable, Equatable, Sendable {
    public enum Timing: Codable, Equatable, Sendable {
        case linear
        case easeIn
        case easeOut
        case easeInOut
        case circularEaseIn
        case circularEaseOut
        case circularEaseInOut
        case bezier(start: CGPoint, end: CGPoint)

        fileprivate var curve: UnitCurve {
            switch self {
            case .linear: .linear
            case .easeIn: .easeIn
            case .easeOut: .easeOut
            case .easeInOut: .easeInOut
            case .circularEaseIn: .circularEaseIn
            case .circularEaseOut: .circularEaseOut
            case .circularEaseInOut: .circularEaseInOut
            case .bezier(let start, let end): .bezier(startControlPoint: UnitPoint(x: start.x, y: start.y), endControlPoint: UnitPoint(x: end.x, y: end.y))
            }
        }
    }

    case spring(duration: TimeInterval = 0.26, bounce: Double = 0.15)
    case timing(Timing, duration: TimeInterval = 0.22)

    var animation: Animation {
        switch self {
        case .spring(let duration, let bounce): .spring(duration: duration, bounce: bounce)
        case .timing(let timing, let duration): .timingCurve(timing.curve, duration: duration)
        }
    }
}

public struct ZonePreviewConfiguration: Codable, Equatable, Sendable {
    public enum Visibility: String, Codable, Equatable, Sendable {
        case always
        case snappingOnly
        case hidden
    }

    public var appearance = ZoneAppearance.glass
    public var origin = ZonePreviewOrigin.targetCenter
    public var originHalfExtent: CGFloat?
    public var curve = ZonePreviewCurve.spring()
    public var borderWidth: Float = 1.5
    public var glowRadius: Float = 14
    public var mergeDistance: Float = 24
    public var shadowFeather: Float = 10
    public var hdrBoost: Float = 0.2
    public var glassRimIntensity: Float = 1
    public var glassThickness: Float?
    public var lighting: OverlayLighting?
    public var continuousCorners = true
    public var cornerRadii = BezelRadii.uniform(16)
    public var padding: CGFloat = 24
    public var visibility = Visibility.always
    public var matchesWindowCornerRadii = false

    public init() {}

    public func standardLook(of part: ZonePart) -> [RegionStyle] {
        let width = CGFloat(borderWidth)
        switch part {
        case .zone(_, let state):
            let isActive = state != .resting
            let (fill, edge): (LayerColor, LayerColor) = isActive ? (.theme(\.selection), .theme(\.accent)) : (.theme(\.panel), .theme(\.border))
            let (light, gain) = (lighting ?? OverlayLighting(), isActive ? 1 + hdrBoost : 1)
            let glow: [LayerStyle] = isActive && glowRadius > 0 ? [.glow(radius: 3 * CGFloat(glowRadius), opacity: gain)] : []
            let wash: [LayerStyle] = isActive || appearance == .custom ? [.stroke(.wash(toward: light.angle), opacity: gain).colored(.theme(\.accent))] : []
            let paint = RegionStyle(styles: [.shadow(radius: 3 * CGFloat(shadowFeather), offset: .zero, opacity: 1).cutOut] + glow + [.fill(opacity: gain).colored(fill)] + wash)
            let isGlass = appearance == .glass
            let line = isGlass ? RegionLine.lit(from: light.angle, shade: light.shade(or: 0.35), thickness: width, side: -1) : RegionLine(thickness: width, side: -1)
            return [paint, RegionStyle(surface: isGlass ? light.glass(thickness: clampedHUDMetric(glassThickness ?? 6), strength: glassRimIntensity) : nil, styles: [.stroke(line).colored(edge)])]
        case .drop(_, let isChosen):
            let fill: [LayerStyle] = isChosen ? [.fill(opacity: 0.45).colored(.theme(\.border))] : []
            return [RegionStyle(styles: fill + [.stroke(RegionLine(thickness: width)).colored(.theme(\.accent))])]
        }
    }

    mutating func clamp() {
        originHalfExtent = originHalfExtent.flatMap { $0.isFinite ? max(0, $0) : nil }
        (borderWidth, glowRadius, mergeDistance, shadowFeather, hdrBoost, glassRimIntensity, padding) = clampedHUDMetrics(
            borderWidth, glowRadius, mergeDistance, shadowFeather, hdrBoost, glassRimIntensity, padding)
    }
}

struct ZonePreviewEntrance {
    let id = UUID()
    let displayID: Display.ID
    let frame: CGRect
}

@MainActor public final class ZonePreviewOverlayController: SnapPreview {
    public var configuration: ZonePreviewConfiguration { didSet { refresh() } }
    private let looks: OverlayLooks
    private let host: PanelHost
    private var panels: [Display.ID: SurfacePanel<ZonePreviewOverlayView>] = [:]
    private var preview: (snapshot: ZonePreviewSnapshot, cursor: CGPoint?, accent: AdaptiveColor?)?
    private var entrance: ZonePreviewEntrance?

    public init(configuration: ZonePreviewConfiguration = ZonePreviewConfiguration(), looks: OverlayLooks = .standard, host: PanelHost = .live) {
        self.configuration = configuration
        self.looks = looks
        self.host = host
    }

    public var isVisible: Bool { panels.values.contains(where: \.isPresented) }

    public func show(_ snap: EdgeSnap, at frame: CGRect, for window: NSWindow?, cursor: CGPoint) {
        let zone = frame.applying(.quartzToAppKit)
        let corners = window?.contentView?.effectiveCornerRadii.map { radii in
            BezelRadii(topLeading: radii.topLeft, topTrailing: radii.topRight, bottomLeading: radii.bottomLeft, bottomTrailing: radii.bottomRight)
        }
        present(
            ZonePreviewSnapshot(
                displayID: snap.displayID, canvasBounds: zone, zoneRects: [zone], activeIndices: [0], windowFrame: window?.frame.applying(.quartzToAppKit), windowCornerRadii: corners,
                displays: Desktop.Display.screens(), isSnapping: true), cursor: cursor)
    }

    func present(_ snapshot: ZonePreviewSnapshot, cursor: CGPoint?, accent: AdaptiveColor? = nil) {
        var next = snapshot
        next.cursor = nil
        switch preview {
        case let current? where current.snapshot == next && current.accent == accent: ()
        case .some, nil:
            preview = (next, cursor, accent)
            refresh()
        }
    }

    private func refresh() {
        var style = configuration
        style.clamp()
        let admitted = preview.flatMap { candidate in
            switch (style.visibility, candidate.snapshot.isSnapping) {
            case (.always, _), (.snappingOnly, true): candidate
            case (.snappingOnly, false), (.hidden, _): nil
            }
        }
        switch admitted {
        case .some(let (snapshot, cursor, accent)):
            let current: ZonePreviewEntrance =
                switch entrance {
                case let previous? where previous.displayID == snapshot.displayID: previous
                case .some: ZonePreviewEntrance(displayID: snapshot.displayID, frame: snapshot.target)
                case nil:
                    ZonePreviewEntrance(
                        displayID: snapshot.displayID, frame: style.origin.frame(for: snapshot.target, cursor: cursor, windowFrame: snapshot.windowFrame, halfExtent: style.originHalfExtent))
                }
            entrance = current
            let padding = max(style.padding, snapshot.spread(style, looks: looks) + 2 / (NSScreen.screens.map(\.backingScaleFactor).min() ?? 1))
            let surfaces = snapshot.surfaces(from: current.frame, padding: padding)
            let visible = Set(surfaces.map(\.0))
            panels.filter { !visible.contains($0.key) }.values.forEach { panel in panel.dismiss(animated: false) }
            surfaces.forEach { id, canvas in
                let panel = panels[id] ?? SurfacePanel(profile: .hudOverlay(), transitionConfiguration: .reduced, host: host)
                panels[id] = panel
                let screen = NSScreen.screens.first { $0.cgDirectDisplayID == id.rawValue }
                let scale = screen?.backingScaleFactor ?? 1
                let bounds = canvas.pixelAligned(scale: scale)
                panel.show(at: .frame(bounds.applying(.quartzToAppKit)), referenceScreen: screen) {
                    ZonePreviewOverlayView(snapshot: snapshot, canvas: bounds, configuration: style, looks: looks, entrance: current, accent: accent)
                }
            }
        case nil:
            entrance = nil
            panels.values.forEach { panel in panel.dismiss(animated: false) }
        }
    }

    public func dismiss(animated: Bool = false) {
        preview = nil
        entrance = nil
        panels.values.forEach { panel in panel.dismiss(animated: animated) }
    }
}

struct ZonePreviewOverlayView: View {
    @Environment(\.themeAccent) private var inheritedAccent
    @State private var entered: UUID?

    let snapshot: ZonePreviewSnapshot
    let canvas: CGRect
    let configuration: ZonePreviewConfiguration
    let looks: OverlayLooks
    let entrance: ZonePreviewEntrance
    let accent: AdaptiveColor?

    var body: some View {
        let (zone, timing): (CGRect, Motion.Timing) = entered == entrance.id ? (snapshot.target, .custom(configuration.curve.animation)) : (entrance.frame, .instant)
        ZonePreviewCanvas(zone: zone, snapshot: snapshot, canvas: canvas, configuration: configuration, looks: looks).motionAnimation(timing, value: zone, fallback: .fade).id(entrance.id)
            .onChange(of: entrance.id, initial: true) { entered = entrance.id }.environment(\.layoutDirection, .leftToRight).environment(\.themeAccent, accent ?? inheritedAccent).accessibilityHidden(true)
    }
}

@Animatable private struct ZonePreviewCanvas: View {
    var zone: CGRect
    let snapshot: ZonePreviewSnapshot
    let canvas: CGRect
    let configuration: ZonePreviewConfiguration
    let looks: OverlayLooks

    var body: some View { RegionSurface(snapshot.groups(placing: zone, in: canvas, configuration, looks: looks)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGIONS]

extension ZonePreviewSnapshot {
    func groups(placing zone: CGRect, in canvas: CGRect, _ configuration: ZonePreviewConfiguration, looks: OverlayLooks = .standard) -> [RegionGroup] {
        let target = target
        let (width, height) = (target.width > 0 ? zone.width / target.width : 1, target.height > 0 ? zone.height / target.height : 1)
        let still = CGAffineTransform(translationX: -canvas.minX, y: -canvas.minY)
        let moved = CGAffineTransform(a: width, b: 0, c: 0, d: height, tx: zone.minX - target.minX * width, ty: zone.minY - target.minY * height).concatenating(still)
        let radii = (configuration.matchesWindowCornerRadii ? windowCornerRadii : nil) ?? configuration.cornerRadii
        let merges = spannedIndices.count > 1
        let zones = zoneRects.enumerated().map { index, rect -> (index: Int, state: ZonePart.State, region: SurfaceRegion) in
            let state: ZonePart.State = spannedIndices.contains(index) ? .spanned : activeIndices.contains(index) ? .active : .resting
            let moves = merges ? state == .spanned : state != .resting
            return (index, state, SurfaceRegion(rect.applying(moves ? moved : still), radii: radii.rectangle, smoothness: configuration.continuousCorners ? 1 : 0))
        }
        let (apart, joined) = zones.partitioned { zone in merges && zone.state == .spanned }
        let single = apart.flatMap { zone in looks.zone(.zone(zone.index, zone.state), configuration).map { style in RegionGroup(zone.region, style: style) } }
        let together = joined.first.map { first in
            looks.zone(.zone(first.index, .spanned), configuration).map { style in RegionGroup(joined.map(\.region), flow: CGFloat(configuration.mergeDistance), style: style) }
        }
        let sides = guide?.sides(inset: CGFloat(configuration.borderWidth) / 2, radii: radii, placed: still).flatMap { side in
            looks.zone(.drop(side.edge, isChosen: side.isChosen), configuration).map { style in RegionGroup(side.region, style: style) }
        }
        return single + (together ?? []) + (sides ?? [])
    }

    fileprivate func spread(_ configuration: ZonePreviewConfiguration, looks: OverlayLooks) -> CGFloat {
        let thrown = groups(placing: target, in: .zero, configuration, looks: looks).map { group in group.spread() }.max() ?? 0
        return thrown + (spannedIndices.count > 1 ? CGFloat(configuration.mergeDistance) : 0)
    }
}

extension DragDropTarget {
    func sides(inset: CGFloat, radii: BezelRadii, placed: CGAffineTransform) -> [(edge: Direction?, isChosen: Bool, region: SurfaceRegion)] {
        let frame = bounds.applying(placed).insetBy(dx: inset, dy: inset)
        let hole = min(max(2 * centerHalfFraction, 0), 1)
        let outer = radii.rectangle(insetBy: inset)
        let chosen: Direction? =
            switch zone {
            case .centerSwap, .centerStack: nil
            case .split(let edge): edge
            }
        let (upright, level) = (Angle.radians(2 * atan2(frame.width, frame.height)), Angle.radians(2 * atan2(frame.height, frame.width)))
        let arcs: [(Direction, SurfaceRegion.Arc)] = [
            (.up, .init(middle: .degrees(-90), width: upright)), (.right, .init(middle: .zero, width: level)), (.down, .init(middle: .degrees(90), width: upright)),
            (.left, .init(middle: .degrees(180), width: level))
        ]
        let middle = SurfaceRegion(frame.insetBy(dx: frame.width * (1 - hole) / 2, dy: frame.height * (1 - hole) / 2), radii: radii.rectangle(insetBy: inset, scaledBy: hole))
        return arcs.map { edge, arc in (edge, chosen == edge, SurfaceRegion(frame, radii: outer, hole: hole, arc: arc)) } + [(nil, chosen == nil, middle)]
    }
}

extension BezelRadii {
    var rectangle: RectangleCornerRadii { rectangle(insetBy: 0) }

    func rectangle(insetBy inset: CGFloat, scaledBy scale: CGFloat = 1) -> RectangleCornerRadii {
        let kept = { (radius: Double) in max(CGFloat(radius) - inset, 0) * scale }
        return RectangleCornerRadii(topLeading: kept(topLeading), bottomLeading: kept(bottomLeading), bottomTrailing: kept(bottomTrailing), topTrailing: kept(topTrailing))
    }
}

// --- [LIGHT]

extension OverlayLighting {
    var angle: Angle { .degrees(Double(angleDegrees.isFinite ? angleDegrees : Self().angleDegrees)) }

    func shade(or standard: Float) -> Float { ambient.flatMap { level in level.isFinite ? min(max(level, 0), 1) : nil } ?? standard }

    func glass(thickness: Float, strength: Float) -> LayerSurface? {
        let toward = SIMD3(Float(0.6 * cos(angle.radians)), Float(0.6 * sin(angle.radians)), 0.8)
        let lamp = LayerLamp(placement: .distant(toward: toward, radius: .radians(0.28)), intensity: 2.4 * strength)
        return thickness > 0
            ? LayerSurface(
                profile: LayerProfile(rise: .points(Double(thickness)), width: .share(0.125), cornerShare: 1), material: .glass(roughness: 0.24, dispersion: 0),
                backing: LayerBacking(thickness: .points(Double(thickness))), lighting: LayerLighting(lamps: [lamp], room: LayerRoom(intensity: 0.36 * strength))) : nil
    }
}
