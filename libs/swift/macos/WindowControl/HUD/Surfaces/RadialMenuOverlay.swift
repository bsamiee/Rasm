internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Effects
internal import Foundation
internal import Interface
internal import OverlayLayout
internal import QuartzCore
internal import SwiftUI
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct RadialMenuSlotDescriptor: Codable, Hashable, Sendable {
    public var systemImage: String
    public var title: String

    public init(systemImage: String, title: String) { (self.systemImage, self.title) = (systemImage, title) }
}

public struct RadialMenuConfiguration: Codable, Equatable, Sendable {
    // --- [DEFAULTS]

    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var cornerRadius: CGFloat = 40
        public var thickness: CGFloat = 22
        public var rimIntensity: Float = 0.45
        public var rippleAmplitude: Float = 0.35
        public var hdrBoost: Float = 0.15
        public var entryScale: Float = 0.84
        public var segmentCount: UInt32 = 48
        public var minimumSegments: UInt32 = 3
        public var glyphScaleRatio: CGFloat = 0.8
        public var timeWrapSeconds: Double = 3_600

        public init() {}
    }

    // --- [STYLE]

    public var size: CGSize
    public var cornerRadius: CGFloat
    public var thickness: CGFloat
    public var borderWidth: CGFloat?
    public var rimIntensity: Float
    public var rippleAmplitude: Float
    public var hdrBoost: Float
    public var entryScale: Float
    public var segmentCount: UInt32
    public var fillRing: Bool
    public var slots: [Int: RadialMenuSlotDescriptor]
    public var center: RadialMenuSlotDescriptor?
    public var isHidden: Bool?

    public init(
        size: CGSize = .zero, cornerRadius: CGFloat = Defaults.standard.cornerRadius, thickness: CGFloat = Defaults.standard.thickness, borderWidth: CGFloat? = nil,
        rimIntensity: Float = Defaults.standard.rimIntensity, rippleAmplitude: Float = Defaults.standard.rippleAmplitude, hdrBoost: Float = Defaults.standard.hdrBoost,
        entryScale: Float = Defaults.standard.entryScale, segmentCount: UInt32 = Defaults.standard.segmentCount, fillRing: Bool = false, slots: [Int: RadialMenuSlotDescriptor] = [:],
        center: RadialMenuSlotDescriptor? = nil, isHidden: Bool? = nil
    ) {
        self.size = size
        self.cornerRadius = cornerRadius
        self.thickness = thickness
        self.borderWidth = borderWidth
        self.rimIntensity = rimIntensity
        self.rippleAmplitude = rippleAmplitude
        self.hdrBoost = hdrBoost
        self.entryScale = entryScale
        self.segmentCount = segmentCount
        self.fillRing = fillRing
        self.slots = slots
        self.center = center
        self.isHidden = isHidden
    }

    // --- [GEOMETRY]

    var clamped: Self {
        Self(
            size: size.isPositiveFinite ? size : .zero, cornerRadius: cornerRadius.isFinite ? max(0, cornerRadius) : 0, thickness: thickness.isFinite ? max(0, thickness) : 0,
            borderWidth: borderWidth.flatMap { $0.isFinite ? max(0, $0) : nil }, rimIntensity: rimIntensity.isFinite ? max(0, rimIntensity) : 0,
            rippleAmplitude: rippleAmplitude.isFinite ? max(0, rippleAmplitude) : 0, hdrBoost: hdrBoost.isFinite ? max(0, hdrBoost) : 0,
            entryScale: entryScale.isFinite ? min(max(entryScale, 0), 1) : 1, segmentCount: max(Defaults.standard.minimumSegments, segmentCount), fillRing: fillRing, slots: slots, center: center,
            isHidden: isHidden)
    }

    func canvasSize(for metrics: RadialMetrics, pixelScale: CGFloat) -> CGSize {
        let pixelLength = 1 / (pixelScale.isFinite && pixelScale > 0 ? pixelScale : 1)
        let diameter = 2 * (metrics.outerRadius + (borderWidth ?? pixelLength) + 2 * pixelLength)
        return CGSize(width: max(diameter, size.width), height: max(diameter, size.height))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class RadialMenuOverlayController {
    private static let titles = Dictionary(WindowCommandEntity.catalog.map { entity in (entity.command, entity.title) }, uniquingKeysWith: { first, _ in first })

    private var configuration: RadialMenuConfiguration
    private let onTap: @MainActor () -> Void
    private let panel: SurfacePanel<RadialMenuOverlayView?>
    private var invocation: (state: RadialState, selection: WindowCommand?, metrics: RadialMetrics, canAdvance: Bool, accent: AdaptiveColor?)?
    private var appeared: CFTimeInterval?

    var isVisible: Bool { panel.isPresented }

    init(
        configuration: RadialMenuConfiguration = RadialMenuConfiguration(), makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live, onTap: @escaping @MainActor () -> Void
    ) {
        let clamped = configuration.clamped
        self.configuration = clamped
        self.onTap = onTap
        self.panel = SurfacePanel(
            profile: .hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(clamped.cornerRadius), interactive: true), makePanel: makePanel, spaceBinder: spaceBinder,
            presenter: presenter
        ) { RadialMenuOverlayView?.none }
    }

    func show(_ state: RadialState, selection: WindowCommand?, metrics: RadialMetrics, canAdvance: Bool = false, accent: AdaptiveColor? = nil) {
        invocation = (state, selection, metrics, canAdvance, accent)
        refresh()
    }

    func hide() {
        invocation = nil
        refresh()
    }

    func configure(_ configuration: RadialMenuConfiguration) {
        self.configuration = configuration.clamped
        refresh()
    }

    private func refresh() {
        switch (invocation, configuration.isHidden == true) {
        case (let invocation?, false):
            let (state, selection, metrics, canAdvance, accent) = invocation
            let time = appeared ?? CACurrentMediaTime()
            appeared = time
            let descriptor = selection.flatMap { _ in
                switch state.currentSlot {
                case let slot?: configuration.slots[slot]
                case nil: configuration.center
                }
            }
            let icon =
                descriptor.flatMap { slot in NSImage(systemSymbolName: slot.systemImage, accessibilityDescription: nil).map { _ in RadialIcon.symbol(slot.systemImage) } } ?? RadialIcon(selection)
            let title = descriptor?.title ?? selection.map { Self.titles[$0] ?? $0.radialTitle } ?? String(localized: "No Window Action")
            let origin = state.origin.applying(.quartzToAppKit)
            let screen = NSScreen.screens.first { $0.frame.contains(origin) }
            let size = configuration.canvasSize(for: metrics, pixelScale: screen?.backingScaleFactor ?? 1)
            let diameter = metrics.commitRadius * 2
            let profile = PanelProfile.hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(configuration.cornerRadius), interactive: canAdvance)
            switch panel.profile {
            case let current where current == profile: ()
            default: panel.applyProfile(profile)
            }
            panel.setHitRegion { point, bounds in canAdvance && hypot(point.x - bounds.midX, point.y - bounds.midY) <= diameter / 2 }
            panel.updateContent(
                RadialMenuOverlayView(
                    state: state, metrics: metrics, selected: selection != nil, title: title, icon: icon, configuration: configuration, appeared: time, accent: accent, actionDiameter: diameter,
                    onTap: canAdvance ? onTap : nil))
            panel.show(at: .frame(CGRect(origin: origin, size: .zero).insetBy(dx: -size.width / 2, dy: -size.height / 2)), referenceScreen: screen)
        case (nil, _), (_, true):
            appeared = nil
            panel.dismiss(animated: false)
            panel.updateContent(nil)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowCommand {
    fileprivate var radialTitle: String {
        switch self {
        case .custom(let name, _): name
        case .cycle: String(localized: "Cycle Window Placement")
        case .paired(let primary, _): primary.radialTitle
        case .place(.region), .place(.aligned), .place(.custom), .place(.proportional): String(localized: "Place Window")
        case .place(.reasonableSize): String(localized: "Use Reasonable Size")
        case .place(.maximizeAxis(.horizontal)): String(localized: "Maximize Width")
        case .place(.maximizeAxis(.vertical)): String(localized: "Maximize Height")
        case .place(.move): String(localized: "Move Window")
        case .place(.resize), .place(.adjustSize), .place(.scale): String(localized: "Resize Window")
        case .place(.fill): String(localized: "Fill Empty Space")
        case .snapEdge: String(localized: "Snap to Edge")
        case .zone(let index): String(localized: "Place in Zone \(index == .max ? index : index + 1)")
        case .zoneSpan: String(localized: "Span Zones")
        case .tileFocus: String(localized: "Focus Tile")
        case .tileSwap: String(localized: "Swap Tiles")
        case .tileMove: String(localized: "Move Tile")
        case .tilePromote: String(localized: "Promote Tile")
        case .tileToggleFloat: String(localized: "Toggle Floating")
        case .tileBalance: String(localized: "Balance Tiles")
        case .tileFlatten: String(localized: "Flatten Tiles")
        case .tileLayout: String(localized: "Change Tiling Layout")
        case .tileAll: String(localized: "Tile All Windows")
        case .cascadeAll: String(localized: "Cascade All Windows")
        case .stripMove: String(localized: "Move Strip Column")
        case .stripResize: String(localized: "Resize Strip Column")
        case .stripCenter: String(localized: "Center Strip Column")
        case .stripToggleTabbed: String(localized: "Toggle Tabbed Strip")
        case .stripConsume: String(localized: "Consume into Strip Column")
        case .stripExpel: String(localized: "Expel from Strip Column")
        case .switcherOpen: String(localized: "Open Window Switcher")
        case .switcherMove: String(localized: "Move Switcher Selection")
        case .system(.close), .switcherAction(.close): String(localized: "Close Window")
        case .system(.minimize), .switcherAction(.minimize): String(localized: "Minimize Window")
        case .system(.minimizeOthers), .switcherAction(.minimizeOthers): String(localized: "Minimize Other Windows")
        case .system(.fullscreen), .switcherAction(.fullscreen): String(localized: "Toggle Full Screen")
        case .system(.hide), .switcherAction(.hide): String(localized: "Hide Application")
        case .system(.quit), .switcherAction(.quit): String(localized: "Quit Application")
        case .editZones, .zones(.edit): String(localized: "Edit Zones")
        case .zones(.assign), .zones(.quickSwitch): String(localized: "Switch Zone Layout")
        case .zones(.cycleTab): String(localized: "Cycle Zone Tab")
        case .workspace(.capture), .workspace(.editCapture): String(localized: "Capture Workspace")
        case .workspace(.apply), .workspace(.applyNamed), .workspace(.switchTo): String(localized: "Switch Workspace")
        case .workspace(.save): String(localized: "Save Workspace")
        case .workspace(.delete): String(localized: "Delete Workspace")
        case .workspace(.undoLayout): String(localized: "Undo Workspace Layout")
        case .workspace(.redoLayout): String(localized: "Redo Workspace Layout")
        case .workspace(.toggleScratchpad): String(localized: "Toggle Scratchpad")
        case .workspace(.setLayoutMode): String(localized: "Change Layout Mode")
        case .workspace(.moveWindow): String(localized: "Move Window to Workspace")
        case .display: String(localized: "Move to Display")
        case .space: String(localized: "Switch Space")
        case .stash: String(localized: "Stash Window")
        case .unstash: String(localized: "Unstash Window")
        case .undo: String(localized: "Undo Window Move")
        case .initial: String(localized: "Restore Initial Frame")
        }
    }
}

extension RadialState {
    func uniforms(
        metrics: RadialMetrics, selected: Bool, configuration: RadialMenuConfiguration, viewport: HUDOverlayViewport, context: EffectContext, entry: Float?, time: Float
    ) -> RadialMenuUniforms {
        let center = SIMD2<Float>(Float(viewport.size.width), Float(viewport.size.height)) * 0.5
        let outer = Float(metrics.outerRadius)
        let sector = metrics.sector(at: currentSlot ?? 0, count: slotCount)
        let angle = sector.angle * (.pi / 180)
        let pointer: SIMD2<Float> = center + SIMD2<Float>(Float(accumulatedDelta.dx), Float(accumulatedDelta.dy))
        let axis = SIMD2<Float>(Float(sin(angle)), Float(-cos(angle)))
        let hasSelection = selected && !cancelled
        let flags: RadialMenuFlags = [
            entry == nil ? .reduceMotion : [], context.reduceTransparency ? .reduceTransparency : [], hasSelection && currentSlot != nil ? .hasSelection : [], configuration.fillRing ? .fillRing : [],
            hasSelection && currentSlot == nil ? .centerSelected : []
        ]
        let perimeter = max(Double(RadialMenuConfiguration.Defaults.standard.minimumSegments), Double(outer) * Double(viewport.pixelScale) * (2 * .pi)).rounded(.up)
        let segments = UInt32(exactly: perimeter).map { count in min(configuration.segmentCount, count) } ?? configuration.segmentCount
        let border = configuration.borderWidth.map(Float.init) ?? context.theme.hairlineWidth
        return RadialMenuUniforms(
            viewport: viewport.abi, primaryColor: context.theme.accent, secondaryColor: context.theme.selection, borderColor: context.theme.border, glowColor: context.theme.accent, center: center,
            pointer: pointer, sectorAxis: axis, sectorCosine: Float(cos(sector.halfWidth * (.pi / 180))), commitRadius: Float(metrics.commitRadius), time: time, progress: entry ?? 1,
            innerRadius: max(0, outer - Float(configuration.thickness)), outerRadius: outer, cornerRadius: min(Float(configuration.cornerRadius), outer), borderWidth: border,
            deadzoneRadius: Float(metrics.deadzoneRadius), ringStepWidth: Float(metrics.ringStepWidth), rimIntensity: configuration.rimIntensity, rippleAmplitude: configuration.rippleAmplitude,
            hdrBoost: configuration.hdrBoost, entryScale: configuration.entryScale, ringIndex: UInt32(clamping: ringIndex), maxVisitedRing: UInt32(clamping: maxVisitedRing), segmentCount: segments,
            flags: flags, ringOrigin: Float(metrics.innerRadius), reserved: (0, 0, 0))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

enum RadialIcon: Equatable {
    case symbol(String)
    case region(CGRect)

    init(_ command: WindowCommand?) {
        self =
            switch command {
            case .place(.region(let rect)): .region(rect)
            case .paired(let primary, _): Self(primary)
            case .place(.maximizeAxis(.horizontal)): .symbol("arrow.left.and.right")
            case .place(.maximizeAxis(.vertical)): .symbol("arrow.up.and.down")
            case .place(.move), .tileMove, .stripMove, .display, .space: .symbol("arrow.up.and.down.and.arrow.left.and.right")
            case .undo, .initial: .symbol("arrow.uturn.backward")
            case .zone, .zoneSpan, .zones, .editZones, .tileAll, .tileLayout: .symbol("square.grid.2x2")
            case .switcherOpen, .switcherMove, .switcherAction: .symbol("macwindow.on.rectangle")
            case .stash: .symbol("tray.and.arrow.down")
            case .unstash: .symbol("tray.and.arrow.up")
            case .system(.close), .system(.quit): .symbol("xmark")
            case .system(.minimize), .system(.minimizeOthers), .system(.hide): .symbol("minus")
            case .system(.fullscreen): .symbol("arrow.up.left.and.arrow.down.right")
            case .place, .custom, .cycle, .snapEdge, .tileFocus, .tileSwap, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .cascadeAll, .stripResize, .stripCenter, .stripToggleTabbed,
                .stripConsume, .stripExpel, .workspace, nil:
                .symbol("macwindow")
            }
    }
}

struct RadialMenuOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    let state: RadialState
    let metrics: RadialMetrics
    let selected: Bool
    let title: String
    let icon: RadialIcon
    let configuration: RadialMenuConfiguration
    let appeared: CFTimeInterval
    let accent: AdaptiveColor?
    let actionDiameter: CGFloat
    let onTap: (@MainActor () -> Void)?

    var body: some View {
        let spatial = motionPolicy.permitsSpatialMotion
        let spring = theme.motion.spring(for: .snappy)
        ZStack {
            HUDMetalCanvas(cadence: spatial ? .display : .demand, accent: accent) { viewport, context, budget in
                let elapsed = context.frameTiming.map { max(0, $0.presentationTimestamp - appeared) } ?? context.time
                let entry: Float? = (spatial && !budget.isPaused ? spring : nil).map { spring in
                    let progress: Double = spring.value(target: 1, time: elapsed)
                    return Float(min(1, max(0, progress)))
                }
                return [
                    .radialMenu(
                        state.uniforms(
                            metrics: metrics, selected: selected, configuration: configuration, viewport: viewport, context: context, entry: entry,
                            time: Float(context.time.truncatingRemainder(dividingBy: RadialMenuConfiguration.Defaults.standard.timeWrapSeconds))))
                ]
            }.allowsHitTesting(false).accessibilityHidden(true)
            switch onTap {
            case let advance?:
                Button(action: advance) { glyph.frame(width: actionDiameter, height: actionDiameter).contentShape(Circle()) }.buttonStyle(.plain).accessibilityLabel(Text("Advance Window Action"))
                    .accessibilityValue(Text(title))
            case nil: glyph.accessibilityLabel(Text(title)).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var glyph: some View {
        let scale = min(theme.spacing.xl, metrics.outerRadius * 2)
        let ratio = RadialMenuConfiguration.Defaults.standard.glyphScaleRatio
        let centered = selected && state.currentSlot == nil
        Group {
            switch icon {
            case .symbol(let name):
                Image(systemName: name).font(.system(size: scale * ratio, weight: .semibold)).contentTransition(.symbolEffect(.replace)).symbolEffect(
                    .drawOn, isActive: centered && motionPolicy.permitsSpatialMotion
                ).accessibilityLabel(Text(title))
            case .region(let region):
                Canvas { context, size in
                    let stroke = theme.spacing.xxs / 2
                    let bounds = CGRect(origin: .zero, size: size).insetBy(dx: stroke, dy: stroke)
                    let outline = Path(roundedRect: bounds, cornerRadius: theme.radii.control / 2)
                    let rect = CGRect(
                        x: bounds.minX + region.minX * bounds.width, y: bounds.minY + region.minY * bounds.height, width: region.width * bounds.width, height: region.height * bounds.height)
                    context.fill(Path { $0.addRect(rect.intersection(bounds)) }, with: .foreground)
                    context.stroke(outline, with: .foreground, lineWidth: stroke)
                }.frame(width: scale, height: scale * ratio)
            }
        }.foregroundStyle(theme.colors.primary)
    }
}
