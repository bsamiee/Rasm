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

    func frame(for target: CGRect, cursor: CGPoint?, windowFrame: CGRect? = nil) -> CGRect {
        let center = CGPoint(x: target.midX, y: target.midY)
        let defaults = ZonePreviewConfiguration.Defaults.standard
        return switch self {
        case .cursor(let point): CGRect(origin: point ?? cursor ?? center, size: .zero).insetBy(dx: -defaults.cursorOriginHalfExtent, dy: -defaults.cursorOriginHalfExtent)
        case .windowFrame(let frame): frame
        case .targetWindow: windowFrame ?? CGRect(origin: center, size: .zero).insetBy(dx: -defaults.centerOriginHalfExtent, dy: -defaults.centerOriginHalfExtent)
        case .targetCenter: CGRect(origin: center, size: .zero).insetBy(dx: -defaults.centerOriginHalfExtent, dy: -defaults.centerOriginHalfExtent)
        }
    }
}

public enum ZonePreviewCurve: Codable, Equatable, Sendable {
    case spring(MotionScale.Token)
    case timing(Timing, duration: TimeInterval = ZonePreviewConfiguration.Defaults.standard.defaultTimingDuration)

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
    // --- [DEFAULTS]

    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var borderWidth: Float = 1.5
        public var glowRadius: Float = 14
        public var morphK: Float = 24
        public var shadowFeather: Float = 10
        public var hdrBoost: Float = 0.2
        public var glassRimIntensity: Float = 0.3
        public var cornerRadius: CGFloat = 16
        public var padding: CGFloat = 24
        public var defaultTimingDuration: TimeInterval = 0.22
        public var cursorOriginHalfExtent: CGFloat = 1
        public var centerOriginHalfExtent: CGFloat = 2

        public init() {}
    }

    // --- [STYLE]

    public enum Visibility: String, Codable, Equatable, Sendable {
        case always
        case snappingOnly
        case hidden
    }

    public var appearance = ZoneAppearance.glass
    public var origin = ZonePreviewOrigin.targetCenter
    public var curve = ZonePreviewCurve.spring(.snappy)
    public var borderWidth = Defaults.standard.borderWidth
    public var glowRadius = Defaults.standard.glowRadius
    public var morphK = Defaults.standard.morphK
    public var shadowFeather = Defaults.standard.shadowFeather
    public var hdrBoost = Defaults.standard.hdrBoost
    public var glassRimIntensity = Defaults.standard.glassRimIntensity
    public var continuousCorners = true
    public var cornerRadii = BezelRadii.uniform(Defaults.standard.cornerRadius)
    public var padding = Defaults.standard.padding
    public var visibility: Visibility?
    public var matchesWindowCornerRadii: Bool?

    public init() {}

    mutating func clamp() {
        borderWidth = borderWidth.isFinite ? max(0, borderWidth) : 0
        glowRadius = glowRadius.isFinite ? max(0, glowRadius) : 0
        morphK = morphK.isFinite ? max(0, morphK) : 0
        shadowFeather = shadowFeather.isFinite ? max(0, shadowFeather) : 0
        hdrBoost = hdrBoost.isFinite ? max(0, hdrBoost) : 0
        glassRimIntensity = glassRimIntensity.isFinite ? max(0, glassRimIntensity) : 0
        padding = padding.isFinite ? max(0, padding) : 0
    }
}

public struct ZonePreviewSnapshot: Equatable, Sendable {
    // --- [GEOMETRY]

    struct DropTarget: Equatable, Sendable {
        let bounds: CGRect
        let zone: DropZone
    }

    public let displayID: DisplayFrame.ID
    public let canvasBounds: CGRect
    public let zoneRects: [CGRect]
    public let activeIndices: Set<Int>
    public var spannedIndices: Set<Int> = []
    var guide: DropTarget?
    var windowFrame: CGRect?
    var windowCornerRadii: BezelRadii?
    var displays: [DisplayFrame] = []
    var isSnapping = false

    var target: CGRect {
        let union = (spannedIndices.isEmpty ? activeIndices : spannedIndices).filter(zoneRects.indices.contains).reduce(CGRect.null) { union, index in union.union(zoneRects[index]) }
        return union.isNull ? canvasBounds : union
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
        case (let snapshot, let cursor, let accent)?:
            let current: ZonePreviewEntrance =
                switch entrance {
                case let previous? where previous.displayID == snapshot.displayID: previous
                case .some: ZonePreviewEntrance(displayID: snapshot.displayID, frame: snapshot.target)
                case nil: ZonePreviewEntrance(displayID: snapshot.displayID, frame: style.origin.frame(for: snapshot.target, cursor: cursor, windowFrame: snapshot.windowFrame))
                }
            entrance = current
            let coverage = snapshot.zoneRects.reduce(current.frame) { bounds, zone in bounds.union(zone) }.union(snapshot.target).union(snapshot.guide?.bounds ?? .null)
            let footprint = coverage.insetBy(dx: -style.padding, dy: -style.padding)
            let surfaces =
                snapshot.displays.isEmpty
                ? [(snapshot.displayID, footprint)]
                : snapshot.displays.compactMap { display -> (DisplayFrame.ID, CGRect)? in
                    let bounds = footprint.intersection(display.bounds)
                    return bounds.isFiniteNonEmpty ? (display.id, bounds) : nil
                }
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
            let visible = CGRect(origin: .zero, size: canvas.size).insetBy(dx: -configuration.padding, dy: -configuration.padding)
            let morphing = snapshot.spannedIndices.count > 1
            let instances = snapshot.zoneRects.enumerated().compactMap { index, rect -> ZoneInstanceInput? in
                let spanned = snapshot.spannedIndices.contains(index)
                let active = spanned || snapshot.activeIndices.contains(index)
                let state: ZoneFlags = [active ? .active : [], spanned ? .spanned : []]
                let bounds = (morphing ? spanned : active) ? rect.applying(transform) : rect.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
                let (fill, border, glow) = active ? (theme.selection, theme.accent, configuration.glowRadius) : (theme.panel, theme.border, 0)
                return bounds.isFiniteNonEmpty && bounds.intersects(visible)
                    ? ZoneInstanceInput(
                        bounds: bounds, fillColor: fill, accentColor: theme.accent, borderColor: border, cornerRadii: radii, borderWidth: configuration.borderWidth, glowRadius: glow,
                        flags: flags.union(state)) : nil
            }
            let input = { (zones: [ZoneInstanceInput]) in
                ZonePassInput(
                    glowColor: theme.accent, shadowColor: context.reduceTransparency ? .zero : theme.shadow, instances: zones, morphK: configuration.morphK, shadowFeather: configuration.shadowFeather,
                    hdrBoost: configuration.hdrBoost, glassRimIntensity: configuration.glassRimIntensity, appearance: configuration.appearance, flags: flags)
            }
            let guides: [TilingGuideInstanceInput] =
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
                        TilingGuideInstanceInput(
                            bounds: bounds, primaryColor: theme.accent, secondaryColor: theme.border, pointer: SIMD2(Float(point.x), Float(point.y)), kind: .dropZone,
                            lineWidth: configuration.borderWidth, centerRatio: Float(DropZone.centerHalfFraction), cornerRadius: Float(radii.topLeading), activeSector: sector)
                    ]
                } ?? []
            let zones: [HUDPass] =
                morphing ? [.zoneQuads(input(instances.filter { !$0.flags.contains(.spanned) })), .zoneField(input(instances.filter { $0.flags.contains(.spanned) }))] : [.zoneQuads(input(instances))]
            return zones + [.tilingGuides(guides)]
        }
    }
}
