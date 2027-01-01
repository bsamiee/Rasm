internal import Algorithms
internal import AppKit
internal import Color
internal import Containers
public import CoreGraphics
internal import Desktop
public import Effects
internal import EffectsLayout
internal import Encoding
internal import Foundation
public import Interface
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONFIGURATION]

public enum RadialMenuPart: Equatable, Sendable {
    case ring
    case slot(Int, isLit: Bool)
    case step(Int)
    case tick(Int)
    case waves(Double, toward: Angle)
    case pointer
    case cover
    case hub
    case center
}

@MemberwiseInit(.public) public struct RadialMenuSlotDescriptor: Codable, Hashable, Sendable {
    public var systemImage: String
    public var title: String

    @MainActor fileprivate var icon: RadialIcon? { NSImage(systemSymbolName: systemImage, accessibilityDescription: nil).map { _ in .symbol(systemImage) } }
}

@DefaultedCodable @MemberwiseInit(.public) public struct RadialMenuConfiguration: Equatable, Sendable {
    public enum Labels: String, CaseIterable, Codable, Sendable {
        case hidden
        case symbols
        case symbolsAndTitle
    }

    public var size: CGSize = .zero
    public var cornerRadius: CGFloat = 40
    public var thickness: CGFloat = 22
    public var borderWidth: CGFloat? = nil
    public var rimIntensity: Float = 0.45
    public var rippleAmplitude: Float = 0.35
    public var rippleWidth: Float = 0.35
    public var rippleCyclesPerSecond: Float = 1
    public var tickStrength: Float = 0.35
    public var stepStrength: Float = 0.25
    public var pointerStrength: Float = 0.5
    public var pointerRadius: CGFloat? = nil
    public var glassThickness: Float? = nil
    public var hdrBoost: Float = 0.15
    public var entryScale: Float = 0.84
    public var slotGap: CGFloat = 0
    public var slotRounding: CGFloat = 0
    public var slotFlow: CGFloat = 0
    public var glyphScaleRatio: CGFloat = 0.8
    public var minimumTitleScale: CGFloat = 0.7
    public var fillRing: Bool = false
    public var slots: [Int: RadialMenuSlotDescriptor] = [:]
    public var center: RadialMenuSlotDescriptor? = nil
    public var isHidden: Bool = false
    public var lighting: OverlayLighting? = nil
    public var labels: Labels = Labels.symbolsAndTitle

    var clamped: Self {
        var value = self
        value.size = size.isPositiveFinite ? size : .zero
        (value.cornerRadius, value.thickness, value.rimIntensity, value.rippleAmplitude, value.rippleCyclesPerSecond, value.hdrBoost, value.glyphScaleRatio) = clampedHUDMetrics(
            cornerRadius, thickness, rimIntensity, rippleAmplitude, rippleCyclesPerSecond, hdrBoost, glyphScaleRatio)
        value.rippleWidth = rippleWidth.clamped(to: 0...0.5, fallback: 0)
        (value.tickStrength, value.stepStrength, value.pointerStrength) = (
            tickStrength.clamped(to: 0...1, fallback: 0), stepStrength.clamped(to: 0...1, fallback: 0), pointerStrength.clamped(to: 0...1, fallback: 0)
        )
        value.borderWidth = borderWidth.finiteLength
        value.entryScale = entryScale.clamped(to: 0...1, fallback: 1)
        value.minimumTitleScale = minimumTitleScale.clamped(to: 0...1, fallback: 1)
        value.pointerRadius = pointerRadius.finiteLength
        value.glassThickness = glassThickness.finiteLength
        (value.slotGap, value.slotRounding, value.slotFlow) = clampedHUDMetrics(slotGap, slotRounding, slotFlow)
        return value
    }

    public func defaultLayers(of part: RadialMenuPart) -> [LayerBody] {
        let light = lighting ?? OverlayLighting()
        let width = borderWidth ?? 1
        let mark = { (strength: Float) in [LayerBody(surface: nil, styles: [.fill(.theme(.primary), opacity: strength)])] }
        return switch part {
        case .ring: [LayerBody(surface: nil, styles: [.fill(.theme(.selected)), .stroke(.wash(toward: light.angle), color: .theme(.accent))])]
        case .slot(_, isLit: false): []
        case .slot(_, isLit: true): [LayerBody(surface: nil, styles: [.fill(.theme(.accent), opacity: 1 + hdrBoost)])]
        case .step: mark(stepStrength)
        case .tick: mark(tickStrength)
        case .waves(let count, let heading):
            [
                LayerBody(
                    surface: nil,
                    styles: [.stroke(.waves(count, toward: heading, softness: rippleWidth, cyclesPerSecond: Double(rippleCyclesPerSecond)), color: .theme(.primary), opacity: rippleAmplitude)])
            ]
        case .pointer: mark(pointerStrength)
        case .cover:
            [
                LayerBody(
                    surface: light.glass(thickness: glassThickness ?? (light.surface == nil ? Float(thickness) / 4 : nil), strength: rimIntensity),
                    styles: [.stroke(.lit(from: light.angle, shade: light.shade(or: 0.5), thickness: width, side: -1), opacity: rimIntensity)])
            ]
        case .hub: [LayerBody(surface: nil, styles: [.stroke(RegionLine(thickness: width))])]
        case .center: [LayerBody(surface: nil, styles: [.fill(.theme(.accent))])]
        }
    }

    fileprivate func pointerRadius(pixelLength: CGFloat) -> CGFloat { pointerRadius ?? 2 * (borderWidth ?? pixelLength) }

    func canvasSize(for metrics: RadialMetrics, sectors: [RadialSector], appearance: OverlayAppearance = .standard, pixelLength: CGFloat) -> CGSize {
        let reach = max(CGFloat(metrics.outerRadius), sectors.map { sector in CGFloat(sector.band.upperBound) }.max() ?? 0)
        let ring = effect_layer_region.ring(center: .zero, radii: 0...reach)
        let context = EffectContext.idle.with { $0.pixelLength = pixelLength }
        let count = metrics.visibleSteps
        func spread(of part: RadialMenuPart) -> CGFloat { appearance.menu(part, self).lazy.map { layer in RegionGroup(ring, layer: layer).spread(in: context) }.max() ?? 0 }
        let base = max(spread(of: .ring), spread(of: .cover), spread(of: .hub), spread(of: .center))
        let pointer = spread(of: .pointer) + pointerRadius(pixelLength: pixelLength)
        let steps = (0..<count).reduce(CGFloat.zero) { widest, index in max(widest, spread(of: .step(index)), spread(of: .tick(index + 1))) }
        let thrown = sectors.reduce(max(base, pointer, steps)) { widest, sector in
            let waves = count > 0 ? spread(of: .waves(2 * metrics.outerRadius / metrics.ringStepWidth, toward: .degrees(sector.angle - 90))) : 0
            return max(widest, waves, spread(of: .slot(sector.id, isLit: false)), spread(of: .slot(sector.id, isLit: true)))
        }
        let diameter = 2 * (reach + thrown + appearance.overscan(pixelLength: pixelLength))
        return CGSize(width: max(diameter, size.width), height: max(diameter, size.height))
    }
}

// --- [CONTROLLER]

@MainActor final class RadialMenuOverlayController {
    private var configuration: RadialMenuConfiguration
    private let appearance: OverlayAppearance
    private let send: @MainActor (RadialInput) -> Void
    private let model: RadialMenuModel
    private let panel: SurfacePanel<ObservedRadialMenu>
    private var invocation: (menu: RadialMenuPresentation, accent: AdaptiveColor?)?
    private var placed: (display: Desktop.Display, frame: CGRect, advanceRadius: Double?)?

    init(configuration: RadialMenuConfiguration = RadialMenuConfiguration(), appearance: OverlayAppearance = .standard, host: PanelHost = .live, send: @escaping @MainActor (RadialInput) -> Void) {
        self.configuration = configuration.clamped
        self.appearance = appearance
        self.send = send
        let model = RadialMenuModel()
        self.model = model
        panel = SurfacePanel(profile: .hudOverlay(), theme: appearance.theme ?? .system, host: host) { ObservedRadialMenu(model: model) }
    }

    func show(_ menu: RadialMenuPresentation, accent: AdaptiveColor? = nil) {
        invocation = (menu, accent)
        refresh()
    }

    func hide() {
        invocation = nil
        refresh()
    }

    func configure(_ configuration: RadialMenuConfiguration) {
        self.configuration = configuration.clamped
        placed = nil
        refresh()
    }

    func extents(of policy: DesktopPolicy, on displays: [Desktop.Display]) -> [Desktop.Display.ID: CGSize] {
        let sectors = policy.radialSectors
        return Dictionary(
            displays.filter(\.canPresent).map { display in
                let style = resolved(on: display)
                return (display.id, style.canvasSize(for: policy.radialMetrics, sectors: sectors, appearance: appearance, pixelLength: 1 / display.drawingScale))
            }
        ) { first, _ in first }
    }

    private func resolved(on display: Desktop.Display) -> RadialMenuConfiguration {
        var resolved = configuration
        resolved.borderWidth = configuration.borderWidth ?? appearance.environment(scale: display.drawingScale).hairlineWidth
        return resolved
    }

    private func refresh() {
        switch (invocation, configuration.isHidden) {
        case (let (menu, accent)?, false) where !menu.display.isRetired && menu.display.quartzToAppKit != nil:
            let configuration = resolved(on: menu.display)
            let pixelLength = 1 / menu.display.drawingScale
            let size = menu.canvasSize ?? configuration.canvasSize(for: menu.metrics, sectors: menu.sectors, appearance: appearance, pixelLength: pixelLength)
            let icons = (configuration.labels == .hidden ? [:] : menu.commands).mapKeyedValues { slot, command in configuration.slots[slot]?.icon ?? RadialIcon(command) }
            let authored = menu.selection.flatMap { _ in menu.selectedID.map { slot in configuration.slots[slot] } ?? configuration.center }
            let title = authored?.title ?? menu.selection.map { command in String(localized: command.title) } ?? String(localized: "No Window Action", bundle: .module)
            let respond: (RadialInput.Action) -> @MainActor () -> Void = { [send] action in { send(RadialInput(invocation: menu.invocation, action: action)) } }
            let choices = menu.isLatched ? menu.sectors.compactMap { sector in menu.commands[sector.id].map { command in (sector.id, command) } } : []
            let content = RadialMenuOverlay.Content(
                sectors: menu.sectors, litID: menu.selectedID, isSelected: menu.selection != nil, title: title, icon: authored?.icon ?? RadialIcon(menu.selection), slots: icons,
                layout: (size, pixelLength), onTap: menu.canAdvance ? respond(.advance) : nil,
                choices: choices.map { slot, command in .init(id: slot, title: configuration.slots[slot]?.title ?? String(localized: command.title), activate: respond(.activate(slot))) })
            var overlay = RadialMenuOverlay(menu.state, metrics: menu.metrics, configuration: configuration, appearance: appearance)
            overlay.content = content
            model.shown = (menu.invocation, overlay, accent)
            place(menu, in: size)
        default:
            placed = nil
            panel.dismiss(animated: false)
            model.shown = nil
        }
    }

    private func place(_ menu: RadialMenuPresentation, in size: CGSize) {
        let frame = CGRect(origin: menu.state.origin, size: .zero).insetBy(dx: -size.width / 2, dy: -size.height / 2)
        let next = (display: menu.display, frame: frame, advanceRadius: menu.canAdvance ? menu.metrics.commitRadius : nil)
        switch menu.display.placement(of: frame) {
        case let placement? where !panel.isPresented || !menu.display.configuration.isCurrentAttachment || placed.map({ $0 != next }) != false:
            panel.applyProfile(.hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(configuration.cornerRadius), interactive: menu.canAdvance))
            panel.setHitRegion { point, bounds in menu.canAdvance && hypot(point.x - bounds.midX, point.y - bounds.midY) <= menu.metrics.commitRadius }
            placed = panel.place(on: menu.display, at: .frame(placement.appKit)).map { _ in next }
        case .some: ()
        case nil: hide()
        }
    }
}

@MainActor @Observable private final class RadialMenuModel { var shown: (id: UUID, menu: RadialMenuOverlay, accent: AdaptiveColor?)? }

private struct ObservedRadialMenu: View {
    @Environment(\.themeAccent) private var inheritedAccent

    @State private var entered: UUID?

    let model: RadialMenuModel

    var body: some View {
        model.shown.map { shown in
            var menu = shown.menu
            menu.entrance = entered == shown.id ? 1 : 0
            return menu.motionAnimation(menu.appearance.menuEntrance, value: entered).id(shown.id).onChange(of: shown.id, initial: true) { entered = shown.id }.environment(
                \.themeAccent, shown.accent ?? inheritedAccent)
        }
    }
}

// --- [VIEW]

@MemberwiseInit(.public) public struct RadialMenuOverlay: View {
    struct Content {
        struct Choice: Identifiable {
            let id: Int
            let title: String
            let activate: @MainActor () -> Void
        }

        var sectors: [RadialSector]
        var litID: Int?
        var isSelected: Bool
        var title: String
        var icon: RadialIcon?
        var slots: [Int: RadialIcon]
        var layout: (size: CGSize, pixelLength: CGFloat)?
        var onTap: (@MainActor () -> Void)?
        var choices: [Choice] = []
    }

    @Init(.ignore) @Environment(\.motionPolicy) private var motionPolicy
    @Init(.ignore) @Environment(\.theme) private var inheritedTheme
    @Init(.ignore) @Environment(\.hairlineWidth) private var hairline
    @Init(.ignore) @Environment(\.pixelLength) private var pixelLength

    @Init(label: "_") public var state: RadialState
    public var metrics: RadialMetrics = .standard
    public var configuration: RadialMenuConfiguration = RadialMenuConfiguration()
    public var entrance: Double = 1
    public var appearance: OverlayAppearance = .standard
    public var onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)? = nil
    @Init(.ignore) fileprivate var content: Content? = nil

    private var theme: Theme { appearance.theme ?? inheritedTheme }

    public var body: some View { configuration.isHidden ? nil : menu }

    private var menu: some View {
        let drawn = content == nil ? resolved : configuration
        let content = content ?? described
        let pixel = content.layout?.pixelLength ?? pixelLength
        let size = content.layout?.size ?? drawn.canvasSize(for: metrics, sectors: content.sectors, appearance: appearance, pixelLength: pixel)
        let center = glyph(content, using: drawn)
        let progress = entrance.clamped(to: 0...1, fallback: 1)
        let groups = state.groups(
            in: size, metrics: metrics, drawn, sectors: content.sectors, lit: content.litID, appearance: appearance, isSelected: content.isSelected, moves: motionPolicy.permitsMotion,
            pixelLength: pixel)
        return ZStack {
            RegionSurface(groups, onPresentation: onPresentation).environment(\.layoutDirection, .leftToRight).frame(width: size.width, height: size.height).allowsHitTesting(false)
                .accessibilityHidden(true)
            ring(content, using: drawn).allowsHitTesting(false).accessibilityHidden(true)
            switch content.onTap {
            case let advance?:
                Button(action: advance) { center.frame(width: 2 * metrics.commitRadius, height: 2 * metrics.commitRadius).contentShape(Circle()) }.buttonStyle(.plain).accessibilityLabel(
                    Text("Advance Window Action", bundle: .module)
                ).accessibilityValue(Text(content.title))
            case nil: center.accessibilityLabel(Text(content.title)).allowsHitTesting(false)
            }
        }.accessibilityActions { ForEach(content.choices) { choice in Button(choice.title, action: choice.activate) } }.scaleEffect(
            CGFloat(drawn.entryScale) + (1 - CGFloat(drawn.entryScale)) * progress
        ).opacity(progress).environment(\.theme, theme)
    }

    private var resolved: RadialMenuConfiguration {
        var drawn = configuration.clamped
        drawn.borderWidth = drawn.borderWidth ?? hairline
        return drawn
    }

    private var described: Content {
        let shown = state.currentSlot.map { configuration.slots[$0] } ?? configuration.center
        let count = state.slotCount
        let slots = configuration.slots.filter { slot, _ in (0..<count).contains(slot) }
        let icons = configuration.labels == .hidden ? [:] : slots.compactMapValues { $0.icon }
        let distinct = 2 * Double.pi * metrics.outerRadius / Double(pixelLength)
        let sector = { (index: Int) in RadialSector.slot(index, count: count, metrics: metrics) }
        let sectors = Double(count) <= distinct ? (0..<count).map(sector) : Set(slots.keys).union([state.currentSlot].compactMap(\.self)).sorted().map(sector)
        return Content(sectors: sectors, litID: state.currentSlot, isSelected: state.currentSlot != nil || configuration.center != nil, title: shown?.title ?? "", icon: shown?.icon, slots: icons)
    }

    private func ring(_ content: Content, using configuration: RadialMenuConfiguration) -> some View {
        let thickness = min(CGFloat(metrics.outerRadius), configuration.thickness)
        let titleWidth = 2 * (CGFloat(metrics.outerRadius) - thickness)
        return ZStack {
            ForEach(content.sectors) { sector in
                let place = sector.center(from: .zero)
                content.slots[sector.id].map { icon in symbol(icon, side: thickness, ratio: configuration.glyphScaleRatio) }?.foregroundStyle(
                    content.isSelected && content.litID == sector.id ? theme.colors.primary : theme.colors.secondary
                ).offset(x: place.x, y: place.y)
            }
            content.isSelected && configuration.labels == .symbolsAndTitle
                ? Text(content.title).font(theme.typography.caption.weight(.medium)).foregroundStyle(theme.colors.primary).lineLimit(1).minimumScaleFactor(configuration.minimumTitleScale).frame(
                    maxWidth: titleWidth
                ).offset(y: metrics.commitRadius + theme.spacing.xs) : nil
        }
    }

    private func glyph(_ content: Content, using configuration: RadialMenuConfiguration) -> some View {
        let side = min(theme.spacing.xl, metrics.outerRadius * 2)
        let isCentered = content.isSelected && content.litID == nil
        return (configuration.labels == .hidden ? nil : content.icon).map { icon in
            symbol(icon, side: side, ratio: configuration.glyphScaleRatio).contentTransition(.symbolEffect(.replace)).symbolEffect(.drawOn, isActive: isCentered && motionPolicy.permitsMotion)
                .foregroundStyle(theme.colors.primary).accessibilityLabel(Text(content.title))
        }
    }

    @ContentBuilder private func symbol(_ icon: RadialIcon, side: CGFloat, ratio: CGFloat) -> some View {
        switch icon {
        case .symbol(let name): Image(systemName: name).font(.system(size: side * ratio, weight: .semibold)).accessibilityHidden(true)
        case .region(let region):
            Canvas { context, size in
                let stroke = theme.spacing.xxs / 2
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: stroke, dy: stroke)
                let outline = Path(roundedRect: bounds, cornerRadius: theme.radii.control / 2)
                context.fill(Path { path in path.addRect(region.denormalized(in: bounds).intersection(bounds)) }, with: .foreground)
                context.stroke(outline, with: .foreground, lineWidth: stroke)
            }.frame(width: side, height: side * ratio)
        }
    }
}

enum RadialIcon: Equatable {
    case symbol(String)
    case region(CGRect)

    init(_ command: WindowCommand?) {
        self =
            switch command {
            case .place(.frame(.region(let rect), _)): .region(rect)
            case .place(.grid(let cell)): .region(cell.region)
            case .paired(let primary, _): Self(primary)
            case let command?: .symbol(command.symbol)
            case nil: .symbol("macwindow")
            }
    }
}

private struct RadialShape {
    let center: CGPoint
    let outer: CGFloat
    let corner: CGFloat

    func band(_ radii: ClosedRange<CGFloat>, arc: (middle: Angle, width: Angle)? = nil, rounding: CGFloat = 0) -> effect_layer_region {
        let half = radii.upperBound
        let share = min(max(2 * corner / outer - 1, 0), 1)
        let eased: CGFloat = share * share * (3 - 2 * share)
        let (frame, radius) = (CGRect(x: center.x - half, y: center.y - half, width: 2 * half, height: 2 * half), corner * half / outer)
        return effect_layer_region(
            frame, radii: .init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius), smoothness: 1 - eased, hole: half > 0 ? radii.lowerBound / half : 0, arc: arc,
            rounding: rounding)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RadialMetrics {
    fileprivate var visibleSteps: Int {
        let steps = ringStepWidth.isFinite && ringStepWidth > 0 ? ((outerRadius - innerRadius) / ringStepWidth).rounded(.up) : 0
        return Int(exactly: max(steps, 0)) ?? 0
    }
}

extension RadialState {
    func groups(
        in size: CGSize, metrics: RadialMetrics, _ configuration: RadialMenuConfiguration, sectors: [RadialSector], lit litID: Int?, appearance: OverlayAppearance = .standard, isSelected: Bool = true,
        moves: Bool = true, pixelLength: CGFloat = 1
    ) -> [RegionGroup] {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let outer = CGFloat(metrics.outerRadius)
        let inner = configuration.fillRing ? 0 : max(0, outer - configuration.thickness)
        let shape = RadialShape(center: center, outer: outer, corner: min(configuration.cornerRadius, outer))
        let parted = configuration.slotGap > 0 || configuration.slotRounding > 0
        let flows = parted && configuration.slotFlow > 0
        let gap: Double = 360 * Double(configuration.slotGap) / (.pi * Double(outer + inner))
        let arc = { (sector: RadialSector, gap: Double) -> (middle: Angle, width: Angle) in (.degrees(sector.angle - 90), .degrees(max(2 * sector.halfWidth - gap, 0))) }
        let sector = { (slot: RadialSector, radii: ClosedRange<CGFloat>) in shape.band(radii, arc: arc(slot, flows ? 0 : gap), rounding: flows ? 0 : configuration.slotRounding) }
        let isRoot = { (sector: RadialSector) in CGFloat(sector.band.upperBound) <= outer }
        let near = min(max(inner, CGFloat(metrics.commitRadius)), outer)
        let extent = { (sector: RadialSector) in isRoot(sector) ? near...outer : CGFloat(sector.band.lowerBound)...CGFloat(sector.band.upperBound) }
        let (children, roots) = sectors.partitioned(by: isRoot)
        let base = parted ? roots.map { slot in shape.band(inner...outer, arc: arc(slot, gap), rounding: configuration.slotRounding) } : [shape.band(inner...outer)]
        let ring = base + children.map { slot in shape.band(extent(slot), arc: arc(slot, gap), rounding: configuration.slotRounding) }
        func styled(_ part: RadialMenuPart, _ regions: [effect_layer_region]) -> [RegionGroup] {
            appearance.menu(part, configuration).map { layer in RegionGroup(regions, flow: regions.count > 1 ? configuration.slotFlow : 0, layer: layer) }
        }
        let isChosen = isSelected && !cancelled
        let lit = isChosen ? sectors.first { sector in sector.id == litID } : nil
        let step = { (index: Double) in CGFloat(metrics.innerRadius + index * metrics.ringStepWidth) }
        let resting: [RegionGroup] = sectors.lazy.filter { $0 != lit }.flatMap { slot in styled(.slot(slot.id, isLit: false), [sector(slot, extent(slot))]) }
        let chosen = lit.map { slot -> [RegionGroup] in
            let band = extent(slot)
            let whole = sector(slot, band)
            let selected = styled(.slot(slot.id, isLit: true), [whole])
            let (first, last) = (max(step(Double(ringIndex)), near), min(step(Double(ringIndex) + 1), outer))
            let inUse = isRoot(slot) && maxVisitedRing > 0 && first < last ? styled(.step(ringIndex), [sector(slot, first...last)]) : []
            let visibleSteps = metrics.visibleSteps
            let count = isRoot(slot) ? min(max(0, maxVisitedRing), visibleSteps) : 0
            let ticks = (0..<count).flatMap { index -> [RegionGroup] in
                let radius = step(Double(index) + 1)
                let line = (radius - pixelLength / 2)...(radius + pixelLength / 2)
                return near < radius && radius < outer ? styled(.tick(index + 1), [sector(slot, line)]) : []
            }
            let ripples = moves && visibleSteps > 0 && configuration.rippleAmplitude > 0 && configuration.rippleWidth > 0 && configuration.rippleCyclesPerSecond > 0
            let waves = ripples ? styled(.waves(2 * metrics.outerRadius / metrics.ringStepWidth, toward: arc(slot, 0).middle), [whole]) : []
            let place = CGPoint(x: center.x + accumulatedDelta.dx, y: center.y + accumulatedDelta.dy)
            let dot = effect_layer_region.ring(center: place, radii: 0...configuration.pointerRadius(pixelLength: pixelLength))
            let pointer = band.contains(hypot(accumulatedDelta.dx, accumulatedDelta.dy)) ? styled(.pointer, [dot]) : []
            return [selected, inUse, ticks, waves, pointer].flatMap(\.self)
        }
        let marks: [RegionGroup] = resting + (chosen ?? [])
        let held: [RegionGroup] = flows && !marks.isEmpty ? [RegionGroup(ring, flow: configuration.slotFlow, layer: LayerBody(surface: nil)).holding(marks)] : marks
        let beneath: [RegionGroup] = styled(.ring, ring) + held
        let covers = styled(.cover, ring)
        let glass = covers.firstIndex { cover in cover.layer.surface != nil }
        let covered: [RegionGroup] = covers.enumerated().map { index, cover in index == glass ? cover.holding(beneath) : cover }
        let disc = { (radius: Double) in effect_layer_region.ring(center: center, radii: 0...CGFloat(radius)) }
        let middle = isChosen && litID == nil ? styled(.center, [disc(metrics.commitRadius)]) : []
        let hub = metrics.deadzoneRadius > 0 ? styled(.hub, [disc(metrics.deadzoneRadius)]) : []
        return [glass == nil ? beneath : [], covered, middle, hub].flatMap(\.self)
    }
}
