internal import Algorithms
public import AppKit
internal import Color
public import Containers
internal import CoreGraphics
public import Desktop
public import Effects
internal import EffectsLayout
public import Foundation
public import Interface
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

public enum ZoneAppearance: String, CaseIterable, Codable, Sendable {
    case system
    case glass
    case custom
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

    public func defaultLayers(of part: ZonePart) -> [LayerBody] {
        let width = CGFloat(borderWidth)
        switch part {
        case .zone(_, let state):
            let isActive = state != .resting
            let (fill, edge): (EffectColor, EffectColor) = isActive ? (.theme(.selected), .theme(.accent)) : (.theme(.panel), .theme(.border))
            let (light, gain): (OverlayLighting, Float) = (lighting ?? OverlayLighting(), isActive ? 1 + hdrBoost : 1)
            let shadow = LayerStyle.shadow(radius: 3 * CGFloat(shadowFeather), offset: .zero, opacity: 1).cutOut
            let glow: LayerStyle? = isActive && glowRadius > 0 ? .glow(radius: 3 * CGFloat(glowRadius), opacity: gain) : nil
            let wash: LayerStyle? = isActive || appearance == .custom ? .stroke(.wash(toward: light.angle), color: .theme(.accent), opacity: gain) : nil
            let styles: [LayerStyle?] = [shadow, glow, .fill(fill, opacity: gain), wash]
            let paint = LayerBody(surface: nil, styles: styles.compactMap(\.self))
            let isGlass = appearance == .glass
            let line = isGlass ? RegionLine.lit(from: light.angle, shade: light.shade(or: 0.35), thickness: width, side: -1) : RegionLine(thickness: width, side: -1)
            return [paint, LayerBody(surface: isGlass ? light.glass(thickness: clampedHUDMetric(glassThickness ?? 6), strength: glassRimIntensity) : nil, styles: [.stroke(line, color: edge)])]
        case .drop(_, let isChosen):
            let styles: [LayerStyle?] = [isChosen ? .fill(.theme(.border), opacity: 0.45) : nil, .stroke(RegionLine(thickness: width), color: .theme(.accent))]
            return [LayerBody(surface: nil, styles: styles.compactMap(\.self))]
        }
    }

    mutating func clamp() {
        originHalfExtent = originHalfExtent.flatMap { $0.isFinite ? max(0, $0) : nil }
        (borderWidth, glowRadius, mergeDistance, shadowFeather, hdrBoost, glassRimIntensity, padding) = clampedHUDMetrics(
            borderWidth, glowRadius, mergeDistance, shadowFeather, hdrBoost, glassRimIntensity, padding)
    }
}

public struct ZonePreviewSnapshot: Editable, Equatable, Sendable {
    public let displayID: Desktop.Display.ID
    public let canvasBounds: CGRect
    public let zoneRects: [CGRect]
    public let activeIndices: Set<Int>
    public var spannedIndices: Set<Int> = []
    var guide: DragDropTarget?
    var windowFrame: CGRect?
    var windowCornerRadii: BezelRadii?
    var displays: [Desktop.Display] = []
    var isSnapping = false
    var cursor: CGPoint?

    var display: Desktop.Display? { displays.first { display in display.id == displayID } }

    var target: CGRect {
        let union = (spannedIndices.isEmpty ? activeIndices : spannedIndices).lazy.filter(zoneRects.indices.contains).map { index in zoneRects[index] }.filter(\.isFiniteNonEmpty).reduce(CGRect.null) {
            union, zone in union.union(zone)
        }
        return union.isNull ? canvasBounds : union
    }

    func surfaces(from entrance: CGRect, padding: CGFloat) -> [(display: Desktop.Display, frame: CGRect)] {
        let covered = zoneRects.filter(\.isFiniteNonEmpty) + [target, guide?.bounds ?? .null]
        let footprint = covered.reduce(entrance) { bounds, zone in bounds.union(zone) }.insetBy(dx: -padding, dy: -padding)
        return displays.map { display in (display, footprint.intersection(display.bounds)) }.filter { _, bounds in bounds.isFiniteNonEmpty }
    }
}

extension ZonePreviewSnapshot {
    public init(on display: Desktop.Display, zoneRects: [CGRect], activeIndices: Set<Int>, spannedIndices: Set<Int> = [], window: WindowSnapshot? = nil, isSnapping: Bool = false) {
        self.init(
            displayID: display.id, canvasBounds: display.bounds, zoneRects: zoneRects, activeIndices: activeIndices, spannedIndices: spannedIndices, windowFrame: window?.frame,
            windowCornerRadii: window?.cornerRadii, displays: [display], isSnapping: isSnapping)
    }

    init(of target: CGRect, spanning isSpanning: Bool, on display: Desktop.Display, among displays: [Desktop.Display], window: WindowSnapshot?) {
        self.init(
            displayID: display.id, canvasBounds: display.bounds, zoneRects: [target], activeIndices: isSpanning ? [] : [0], spannedIndices: isSpanning ? [0] : [], windowFrame: window?.frame,
            windowCornerRadii: window?.cornerRadii, displays: displays, isSnapping: true)
    }
}

struct ZonePreviewEntrance {
    let id = UUID()
    let display: Desktop.Display?
    let frame: CGRect
}

@MainActor public final class ZonePreviewOverlayController: SnapPreview {
    public var configuration: ZonePreviewConfiguration { didSet { refresh() } }
    private let appearance: OverlayAppearance
    private let panels: OverlayPanels<ZonePreviewOverlayView>
    private var preview: (snapshot: ZonePreviewSnapshot, cursor: CGPoint?, accent: AdaptiveColor?)?
    private var entrance: ZonePreviewEntrance?

    public init(configuration: ZonePreviewConfiguration = ZonePreviewConfiguration(), appearance: OverlayAppearance = .standard, host: PanelHost = .live) {
        self.configuration = configuration
        self.appearance = appearance
        panels = OverlayPanels { SurfacePanel(profile: .hudOverlay(), transitionConfiguration: .reduced, host: host) }
    }

    public var isVisible: Bool { panels.isPresented }

    public func show(_ snap: EdgeSnap, at frame: CGRect, for window: NSWindow?, cursor: CGPoint, displays: [Desktop.Display]) {
        let inverse = { (id: Desktop.Display.ID?) in displays.first { display in display.id == id }?.quartzToAppKit?.inverted() }
        let zone = inverse(snap.displayID).map { transform in frame.applying(transform) } ?? .null
        let source = window.flatMap { window in inverse(window.screen?.displayID).map { transform in window.frame.applying(transform) } }
        let corners = window?.contentView?.effectiveCornerRadii.map { radii in
            BezelRadii(topLeading: radii.topLeft, topTrailing: radii.topRight, bottomLeading: radii.bottomLeft, bottomTrailing: radii.bottomRight)
        }
        present(
            ZonePreviewSnapshot(
                displayID: snap.displayID, canvasBounds: zone, zoneRects: [zone], activeIndices: [0], windowFrame: source, windowCornerRadii: corners, displays: displays, isSnapping: true),
            cursor: cursor)
    }

    public func present(_ snapshot: ZonePreviewSnapshot, cursor: CGPoint?, accent: AdaptiveColor? = nil) {
        let next = snapshot.with { next in next.cursor = nil }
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
                case let previous? where previous.display == snapshot.display: previous
                case .some: ZonePreviewEntrance(display: snapshot.display, frame: snapshot.target)
                case nil:
                    ZonePreviewEntrance(
                        display: snapshot.display, frame: style.origin.frame(for: snapshot.target, cursor: cursor, windowFrame: snapshot.windowFrame, halfExtent: style.originHalfExtent))
                }
            entrance = current
            let padding = max(style.padding, snapshot.spread(style, appearance: appearance) + 2 / (snapshot.displays.map(\.drawingScale).min() ?? 1))
            panels.show(snapshot.surfaces(from: current.frame, padding: padding)) { bounds in
                ZonePreviewOverlayView(snapshot: snapshot, canvas: bounds, configuration: style, appearance: appearance, entrance: current, accent: accent)
            }
        case nil:
            entrance = nil
            panels.dismiss(animated: false)
        }
    }

    public func dismiss(animated: Bool = false) {
        preview = nil
        entrance = nil
        panels.dismiss(animated: animated)
    }
}

struct ZonePreviewOverlayView: View {
    @Environment(\.themeAccent) private var inheritedAccent
    @State private var entered: UUID?

    let snapshot: ZonePreviewSnapshot
    let canvas: CGRect
    let configuration: ZonePreviewConfiguration
    let appearance: OverlayAppearance
    let entrance: ZonePreviewEntrance
    let accent: AdaptiveColor?

    var body: some View {
        let (zone, timing): (CGRect, Motion.Timing) = entered == entrance.id ? (snapshot.target, .custom(configuration.curve.animation)) : (entrance.frame, .instant)
        ZonePreviewCanvas(zone: zone, snapshot: snapshot, canvas: canvas, configuration: configuration, appearance: appearance).motionAnimation(timing, value: zone, fallback: .fade).id(entrance.id)
            .onChange(of: entrance.id, initial: true) { entered = entrance.id }.environment(\.layoutDirection, .leftToRight).environment(\.themeAccent, accent ?? inheritedAccent).accessibilityHidden(
                true)
    }
}

@Animatable private struct ZonePreviewCanvas: View {
    var zone: CGRect
    let snapshot: ZonePreviewSnapshot
    let canvas: CGRect
    let configuration: ZonePreviewConfiguration
    let appearance: OverlayAppearance

    var body: some View { RegionSurface(snapshot.groups(placing: zone, in: canvas, configuration, appearance: appearance)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGIONS]

extension ZonePreviewSnapshot {
    func groups(placing zone: CGRect, in canvas: CGRect, _ configuration: ZonePreviewConfiguration, appearance: OverlayAppearance = .standard) -> [RegionGroup] {
        let target = target
        let (width, height): (CGFloat, CGFloat) = (target.width > 0 ? zone.width / target.width : 1, target.height > 0 ? zone.height / target.height : 1)
        let still = CGAffineTransform(translationX: -canvas.minX, y: -canvas.minY)
        let moved = CGAffineTransform(a: width, b: 0, c: 0, d: height, tx: zone.minX - target.minX * width, ty: zone.minY - target.minY * height).concatenating(still)
        let radii = (configuration.matchesWindowCornerRadii ? windowCornerRadii : nil) ?? configuration.cornerRadii
        let merges = spannedIndices.count > 1
        let zones = zoneRects.enumerated().filter { _, rect in rect.isFiniteNonEmpty }.map { index, rect -> (index: Int, state: ZonePart.State, region: effect_layer_region) in
            let state: ZonePart.State = spannedIndices.contains(index) ? .spanned : activeIndices.contains(index) ? .active : .resting
            let moves = merges ? state == .spanned : state != .resting
            return (index, state, effect_layer_region(rect.applying(moves ? moved : still), radii: radii.rectangle, smoothness: configuration.continuousCorners ? 1 : 0))
        }
        let (apart, joined) = zones.partitioned { zone in merges && zone.state == .spanned }
        let single = apart.flatMap { zone in appearance.zone(.zone(zone.index, zone.state), configuration).map { layer in RegionGroup(zone.region, layer: layer) } }
        let together = joined.first.map { first in
            appearance.zone(.zone(first.index, .spanned), configuration).map { layer in RegionGroup(joined.map(\.region), flow: CGFloat(configuration.mergeDistance), layer: layer) }
        }
        let sides = guide?.sides(inset: CGFloat(configuration.borderWidth) / 2, radii: radii, placed: still).flatMap { side in
            appearance.zone(.drop(side.edge, isChosen: side.isChosen), configuration).map { layer in RegionGroup(side.region, layer: layer) }
        }
        let shown: [[RegionGroup]?] = [single, together, sides]
        return shown.flatMap { groups in groups ?? [] }
    }

    fileprivate func spread(_ configuration: ZonePreviewConfiguration, appearance: OverlayAppearance) -> CGFloat {
        let thrown: CGFloat = groups(placing: target, in: .zero, configuration, appearance: appearance).map { group in group.spread() }.max() ?? 0
        return spannedIndices.count > 1 ? thrown + CGFloat(configuration.mergeDistance) : thrown
    }
}

extension DragDropTarget {
    func sides(inset: CGFloat, radii: BezelRadii, placed: CGAffineTransform) -> [(edge: Direction?, isChosen: Bool, region: effect_layer_region)] {
        let frame = bounds.applying(placed).insetBy(dx: inset, dy: inset)
        let hole = min(max(2 * centerHalfFraction, 0), 1)
        let outer = radii.rectangle(insetBy: inset)
        let chosen: Direction? =
            switch zone {
            case .centerSwap, .centerStack: nil
            case .split(let edge): edge
            }
        let (upright, level) = (Angle.radians(2 * atan2(frame.width, frame.height)), Angle.radians(2 * atan2(frame.height, frame.width)))
        let arcs: [(Direction, (middle: Angle, width: Angle))] = [(.up, (.degrees(-90), upright)), (.right, (.zero, level)), (.down, (.degrees(90), upright)), (.left, (.degrees(180), level))]
        let inward: CGFloat = (1 - hole) / 2
        let middle = effect_layer_region(frame.insetBy(dx: frame.width * inward, dy: frame.height * inward), radii: radii.rectangle(insetBy: inset, scaledBy: hole))
        let rim: [(edge: Direction?, isChosen: Bool, region: effect_layer_region)] = arcs.map { edge, arc in (edge, chosen == edge, effect_layer_region(frame, radii: outer, hole: hole, arc: arc)) }
        return rim + [(nil, chosen == nil, middle)]
    }
}
