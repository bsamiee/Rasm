public import AppKit
public import Desktop
internal import Effects
public import Foundation
public import Interface
internal import OverlayLayout
public import SwiftUI
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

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
    case spring(MotionScale.Token)
    case timing(Timing, duration: TimeInterval = 0.22)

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

    func animation(in scale: MotionScale) -> Animation? {
        switch self {
        case .spring(let token): scale.animation(for: token)
        case .timing(let timing, let duration): scale.animation(timing.curve, duration: duration)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ZonePreviewConfiguration: Codable, Equatable, Sendable {
    // --- [STYLE]

    public enum Visibility: String, Codable, Equatable, Sendable {
        case always
        case snappingOnly
        case hidden
    }

    public var appearance = ZoneAppearance.glass
    public var origin = ZonePreviewOrigin.targetCenter
    public var originHalfExtent: CGFloat?
    public var curve = ZonePreviewCurve.spring(.snappy)
    public var borderWidth: Float = 1.5
    public var glowRadius: Float = 14
    public var morphK: Float = 24
    public var shadowFeather: Float = 10
    public var hdrBoost: Float = 0.2
    public var glassRimIntensity: Float = 0.3
    public var lighting: OverlayLighting?
    public var continuousCorners = true
    public var cornerRadii = BezelRadii.uniform(BezelRadii.standardWindowCorner)
    public var padding: CGFloat = 24
    public var visibility: Visibility?
    public var matchesWindowCornerRadii: Bool?

    public init() {}

    fileprivate func footprintPadding(morphing: Bool, pointsPerPixel: CGFloat) -> CGFloat {
        let reach = CGFloat(max(glowRadius, max(shadowFeather, 0.5))) * CGFloat(overlay_standard_falloff_extent)
        return max(padding, reach + (morphing ? CGFloat(morphK) : 0) + 2 * pointsPerPixel)
    }

    mutating func clamp() {
        originHalfExtent = originHalfExtent.flatMap { $0.isFinite ? max(0, $0) : nil }
        (borderWidth, glowRadius, morphK, shadowFeather, hdrBoost, glassRimIntensity, padding) = clampedHUDMetrics(borderWidth, glowRadius, morphK, shadowFeather, hdrBoost, glassRimIntensity, padding)
    }
}

public struct ZonePreviewSnapshot: Equatable, Sendable {
    // --- [GEOMETRY]

    public let displayID: DisplayFrame.ID
    public let canvasBounds: CGRect
    public let zoneRects: [CGRect]
    public let activeIndices: Set<Int>
    public var spannedIndices: Set<Int> = []
    var guide: DragDropTarget?
    var windowFrame: CGRect?
    var windowCornerRadii: BezelRadii?
    var displays: [DisplayFrame] = []
    var isSnapping = false

    var target: CGRect {
        let union = (spannedIndices.isEmpty ? activeIndices : spannedIndices).filter(zoneRects.indices.contains).reduce(CGRect.null) { union, index in union.union(zoneRects[index]) }
        return union.isNull ? canvasBounds : union
    }

    func surfaces(from entrance: CGRect, padding: CGFloat) -> [(DisplayFrame.ID, CGRect)] {
        let coverage = zoneRects.reduce(entrance) { bounds, zone in bounds.union(zone) }.union(target).union(guide?.bounds ?? .null)
        let footprint = coverage.insetBy(dx: -padding, dy: -padding)
        return displays.isEmpty
            ? [(displayID, footprint)]
            : displays.compactMap { display in
                let bounds = footprint.intersection(display.bounds)
                return bounds.isFiniteNonEmpty ? (display.id, bounds) : nil
            }
    }
}

struct ZonePreviewEntrance {
    let id = UUID()
    let displayID: DisplayFrame.ID
    let frame: CGRect
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class ZonePreviewOverlayController {
    public var configuration: ZonePreviewConfiguration { didSet { refresh() } }
    private let makePanel: @MainActor () -> SurfacePanelWindow
    private let spaceBinder: @MainActor @Sendable (NSWindow) -> Void
    private let presenter: SurfacePanelPresenter
    private var panels: [DisplayFrame.ID: SurfacePanel<ZonePreviewOverlayView?>] = [:]
    private var preview: (snapshot: ZonePreviewSnapshot, cursor: CGPoint?, accent: AdaptiveColor?)?
    private var entrance: ZonePreviewEntrance?

    public var isVisible: Bool { panels.values.contains(where: \.isPresented) }

    public init(
        configuration: ZonePreviewConfiguration = ZonePreviewConfiguration(), makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live
    ) {
        self.configuration = configuration
        self.makePanel = makePanel
        self.spaceBinder = spaceBinder
        self.presenter = presenter
    }

    public func makeSnapPresenter(
        cursorLocation: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation }, window: @escaping @MainActor () -> NSWindow? = { nil }
    ) -> @MainActor @Sendable (CGRect, EdgeSnapState) -> ZonePreviewHandle? {
        let handle = ZonePreviewHandle(
            update: { [self] frame, snap in
                let zone = frame.applying(.quartzToAppKit)
                let displays = Desktop.Display.workAreas().map(\.displayFrame)
                let window = window()
                let corners = window?.contentView?.effectiveCornerRadii.map { radii in
                    BezelRadii(topLeading: radii.topLeft, topTrailing: radii.topRight, bottomLeading: radii.bottomLeft, bottomTrailing: radii.bottomRight)
                }
                present(
                    ZonePreviewSnapshot(
                        displayID: snap.displayID, canvasBounds: zone, zoneRects: [zone], activeIndices: [0], windowFrame: window?.frame.applying(.quartzToAppKit), windowCornerRadii: corners,
                        displays: displays, isSnapping: true), cursor: cursorLocation().applying(.quartzToAppKit))
            }, dismiss: { [self] in dismiss() })
        return { frame, snap in
            handle.update(frame, snap)
            return handle
        }
    }

    func present(_ snapshot: ZonePreviewSnapshot, cursor: CGPoint?, accent: AdaptiveColor? = nil) {
        preview = (snapshot, cursor, accent)
        refresh()
    }

    public func dismiss(animated: Bool = false) {
        preview = nil
        entrance = nil
        panels.values.forEach { panel in
            panel.dismiss(animated: animated)
            (animated ? nil : panel)?.updateContent(nil)
        }
    }

    private func refresh() {
        var style = configuration
        style.clamp()
        let admitted = preview.flatMap { candidate in
            switch (style.visibility ?? .always, candidate.snapshot.isSnapping) {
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
            let pixelLength = 1 / (NSScreen.screens.map(\.backingScaleFactor).min() ?? 1)
            let padding = style.footprintPadding(morphing: snapshot.spannedIndices.count > 1, pointsPerPixel: pixelLength)
            let surfaces = snapshot.surfaces(from: current.frame, padding: padding)
            let visible = Set(surfaces.map(\.0))
            panels.filter { !visible.contains($0.key) }.values.forEach { panel in
                panel.dismiss(animated: false)
                panel.updateContent(nil)
            }
            surfaces.forEach { id, canvas in
                let panel =
                    panels[id]
                    ?? SurfacePanel(profile: .hudOverlay(), transitionConfiguration: .reduced, makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { ZonePreviewOverlayView?.none }
                panels[id] = panel
                let screen = NSScreen.screens.first { $0.cgDirectDisplayID == id.rawValue }
                let scale = screen?.backingScaleFactor ?? 1
                let bounds = canvas.pixelAligned(scale: scale)
                panel.updateContent(ZonePreviewOverlayView(snapshot: snapshot, canvas: bounds, configuration: style, entrance: current, cursor: cursor, accent: accent))
                panel.show(at: .frame(bounds.applying(.quartzToAppKit)), referenceScreen: screen)
            }
        case nil:
            entrance = nil
            panels.values.forEach { panel in
                panel.dismiss(animated: false)
                panel.updateContent(nil)
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ZonePreviewOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @State private var entered: UUID?

    let snapshot: ZonePreviewSnapshot
    let canvas: CGRect
    let configuration: ZonePreviewConfiguration
    let entrance: ZonePreviewEntrance
    let cursor: CGPoint?
    let accent: AdaptiveColor?

    var body: some View {
        let hasEntered = entered == entrance.id
        let zone = hasEntered ? snapshot.target : entrance.frame
        let motion: ZoneFlags = motionPolicy.permitsSpatialMotion ? [] : .reduceMotion
        ZonePreviewCanvas(zone: zone, snapshot: snapshot, canvas: canvas, configuration: configuration, cursor: cursor, accent: accent, motion: motion).motionAnimation(
            hasEntered ? configuration.curve.animation(in: theme.motion) : nil, value: zone, fallback: .fade
        ).id(entrance.id).onChange(of: entrance.id, initial: true) { entered = entrance.id }.accessibilityHidden(true)
    }
}

@Animatable private struct ZonePreviewCanvas: View {
    var zone: CGRect
    let snapshot: ZonePreviewSnapshot
    let canvas: CGRect
    let configuration: ZonePreviewConfiguration
    let cursor: CGPoint?
    let accent: AdaptiveColor?
    let motion: ZoneFlags

    var body: some View {
        HUDMetalCanvas(accent: accent) { _, context, _ in
            let theme = context.theme
            let flags: ZoneFlags = [configuration.continuousCorners ? .continuousCorners : [], motion, context.reduceTransparency ? .reduceTransparency : []]
            let target = snapshot.target
            let width = target.width > 0 ? zone.width / target.width : 1
            let height = target.height > 0 ? zone.height / target.height : 1
            let transform = CGAffineTransform(a: width, b: 0, c: 0, d: height, tx: zone.minX - target.minX * width - canvas.minX, ty: zone.minY - target.minY * height - canvas.minY)
            let radii = configuration.matchesWindowCornerRadii == true ? snapshot.windowCornerRadii ?? configuration.cornerRadii : configuration.cornerRadii
            let morphing = snapshot.spannedIndices.count > 1
            let padding = configuration.footprintPadding(morphing: morphing, pointsPerPixel: context.pixelLength)
            let visible = CGRect(origin: .zero, size: canvas.size).insetBy(dx: -padding, dy: -padding)
            let instances = snapshot.zoneRects.enumerated().compactMap { index, rect -> ZoneInstance? in
                let spanned = snapshot.spannedIndices.contains(index)
                let active = spanned || snapshot.activeIndices.contains(index)
                let state: ZoneFlags = [active ? .active : [], spanned ? .spanned : []]
                let bounds = (morphing ? spanned : active) ? rect.applying(transform) : rect.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
                let (fill, border, glow) = active ? (theme.selection, theme.accent, configuration.glowRadius) : (theme.panel, theme.border, 0)
                return bounds.isFiniteNonEmpty && bounds.intersects(visible)
                    ? ZoneInstance(
                        bounds: bounds, fillColor: fill, accentColor: theme.accent, borderColor: border, cornerRadii: radii, borderWidth: configuration.borderWidth, glowRadius: glow,
                        flags: flags.union(state)) : nil
            }
            let input = { (zones: [ZoneInstance]) in
                ZonePassInput(glowColor: theme.accent, shadowColor: context.reduceTransparency ? .zero : theme.shadow, instances: zones, configuration: configuration, flags: flags)
            }
            let guides: [TilingGuideInstance] =
                snapshot.guide.map { guide in
                    let bounds = guide.bounds.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
                    let point = cursor.map { CGPoint(x: $0.x - canvas.minX, y: $0.y - canvas.minY) } ?? CGPoint(x: bounds.midX, y: bounds.midY)
                    let sector: UInt32 =
                        switch guide.zone {
                        case .centerSwap, .centerStack: 0
                        case .split(.up): 1
                        case .split(.right): 2
                        case .split(.down): 3
                        case .split(.left): 4
                        }
                    return [
                        TilingGuideInstance(
                            bounds: bounds.overlayBounds, primaryColor: theme.accent, secondaryColor: theme.border, pointer: SIMD2(Float(point.x), Float(point.y)),
                            lineWidth: configuration.borderWidth, centerRatio: Float(guide.centerHalfFraction), cornerRadius: Float(radii.topLeading), progress: 1, kind: .dropZone,
                            activeSector: sector)
                    ]
                } ?? []
            let zones: [HUDPass] =
                morphing
                ? [.zoneQuads(input(instances.filter { !$0.stateFlags.contains(.spanned) })), .zoneField(input(instances.filter { $0.stateFlags.contains(.spanned) }))] : [.zoneQuads(input(instances))]
            return zones + [.tilingGuides(guides)]
        }
    }
}
