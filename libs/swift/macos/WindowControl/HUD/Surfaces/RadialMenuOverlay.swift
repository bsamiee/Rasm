internal import AppKit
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
    public var hdrBoost: Float = 0.15
    public var entryScale: Float = 0.84
    public var slotGap: CGFloat = 0
    public var slotRounding: CGFloat = 0
    public var slotFlow: CGFloat = 0
    public var glyphScaleRatio: CGFloat = 0.8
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
        value.rippleWidth = min(0.5, clampedHUDMetric(rippleWidth))
        (value.tickStrength, value.stepStrength, value.pointerStrength) = (min(1, clampedHUDMetric(tickStrength)), min(1, clampedHUDMetric(stepStrength)), min(1, clampedHUDMetric(pointerStrength)))
        value.borderWidth = borderWidth.flatMap { $0.isFinite ? max(0, $0) : nil }
        value.entryScale = entryScale.isFinite ? min(max(entryScale, 0), 1) : 1
        (value.slotGap, value.slotRounding, value.slotFlow) = clampedHUDMetrics(slotGap, slotRounding, slotFlow)
        return value
    }

    func canvasSize(for metrics: RadialMetrics, looks: OverlayLooks = .standard, pixelLength: CGFloat) -> CGSize {
        let ring = effect_layer_region.ring(center: .zero, radii: 0...CGFloat(metrics.outerRadius))
        let parts: [RadialMenuPart] = [.ring, .slot(0, isLit: false), .slot(0, isLit: true), .cover, .hub, .center]
        let layers = parts.flatMap { part in looks.menu(part, self) }
        let thrown: CGFloat = layers.map { layer in RegionGroup(ring, layer: layer).spread() }.max() ?? 0
        let radius: CGFloat = CGFloat(metrics.outerRadius) + thrown + 2 * pixelLength
        let diameter = 2 * radius
        return CGSize(width: max(diameter, size.width), height: max(diameter, size.height))
    }

    public func standardLook(of part: RadialMenuPart) -> [LayerBody] {
        let light = lighting ?? OverlayLighting()
        let width = borderWidth ?? 1
        let mark = { (strength: Float) in [LayerBody(surface: nil, styles: [.fill(.theme(\.primaryInk), opacity: strength)])] }
        return switch part {
        case .ring: [LayerBody(surface: nil, styles: [.fill(.theme(\.selection)), .stroke(.wash(toward: light.angle), color: .theme(\.accent))])]
        case .slot(_, isLit: false): []
        case .slot(_, isLit: true): [LayerBody(surface: nil, styles: [.fill(.theme(\.accent), opacity: 1 + hdrBoost)])]
        case .step: mark(stepStrength)
        case .tick: mark(tickStrength)
        case .waves(let count, let heading):
            [
                LayerBody(surface: nil, styles: [
                    .stroke(.waves(count, toward: heading, softness: rippleWidth, cyclesPerSecond: Double(rippleCyclesPerSecond)), color: .theme(\.primaryInk), opacity: rippleAmplitude)
                ])
            ]
        case .pointer: mark(pointerStrength)
        case .cover:
            [
                LayerBody(
                    surface: light.glass(thickness: Float(thickness) / 4, strength: rimIntensity),
                    styles: [.stroke(.lit(from: light.angle, shade: light.shade(or: 0.5), thickness: width, side: -1), opacity: rimIntensity)])
            ]
        case .hub: [LayerBody(surface: nil, styles: [.stroke(RegionLine(thickness: width))])]
        case .center: [LayerBody(surface: nil, styles: [.fill(.theme(\.accent))])]
        }
    }
}

@MainActor final class RadialMenuOverlayController {
    private var configuration: RadialMenuConfiguration
    private let looks: OverlayLooks
    private let onTap: @MainActor () -> Void
    private let model: RadialMenuModel
    private let panel: SurfacePanel<ObservedRadialMenu>
    private var invocation: (state: RadialState, selection: WindowCommand?, metrics: RadialMetrics, canAdvance: Bool, accent: AdaptiveColor?, commands: [Int: WindowCommand])?
    private var appeared: UUID?
    private var placed: (origin: CGPoint, metrics: RadialMetrics, canAdvance: Bool)?
    private var label: (selection: WindowCommand?, slot: Int?, title: String, icon: RadialIcon)?

    init(configuration: RadialMenuConfiguration = RadialMenuConfiguration(), looks: OverlayLooks = .standard, host: PanelHost = .live, onTap: @escaping @MainActor () -> Void) {
        let clamped = configuration.clamped
        self.configuration = clamped
        self.looks = looks
        self.onTap = onTap
        let model = RadialMenuModel()
        self.model = model
        self.panel = SurfacePanel(profile: .hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(clamped.cornerRadius), interactive: true), host: host) {
            ObservedRadialMenu(model: model)
        }
    }

    func show(_ state: RadialState, selection: WindowCommand?, metrics: RadialMetrics, canAdvance: Bool = false, accent: AdaptiveColor? = nil, commands: [Int: WindowCommand] = [:]) {
        invocation = (state, selection, metrics, canAdvance, accent, commands)
        refresh()
    }

    func hide() {
        invocation = nil
        refresh()
    }

    func configure(_ configuration: RadialMenuConfiguration) {
        self.configuration = configuration.clamped
        (placed, label) = (nil, nil)
        refresh()
    }

    private func refresh() {
        switch (invocation, configuration.isHidden) {
        case (let invocation?, false):
            let (state, selection, metrics, canAdvance, accent, commands) = invocation
            let id = appeared ?? UUID()
            appeared = id
            let current = label.flatMap { label in label.selection == selection && label.slot == state.currentSlot ? label : nil } ?? describe(selection, in: state.currentSlot)
            label = current
            let slots = commands.filter { slot, _ in configuration.labels != .hidden && (0..<state.slotCount).contains(slot) }.mapKeyedValues { slot, command in
                configuration.slots[slot]?.icon ?? RadialIcon(command)
            }
            model.shown = (
                id,
                RadialMenuOverlay(state, metrics: metrics, configuration: configuration, looks: looks).showing(
                    .init(isSelected: selection != nil, title: current.title, icon: current.icon, slots: slots, onTap: canAdvance ? onTap : nil)), accent
            )
            switch placed {
            case let placed? where placed == (state.origin, metrics, canAdvance) && panel.isPresented: ()
            case .some, nil:
                placed = (state.origin, metrics, canAdvance)
                place(at: state.origin.applying(.quartzToAppKit), metrics: metrics, canAdvance: canAdvance)
            }
        case (nil, _), (_, true):
            (appeared, placed, label) = (nil, nil, nil)
            panel.dismiss(animated: false)
            model.shown = nil
        }
    }

    private func describe(_ selection: WindowCommand?, in slot: Int?) -> (selection: WindowCommand?, slot: Int?, title: String, icon: RadialIcon) {
        let authored = selection.flatMap { _ in slot.map { slot in configuration.slots[slot] } ?? configuration.center }
        let title = authored?.title ?? selection.map { command in String(localized: command.title) } ?? String(localized: "No Window Action", bundle: .module)
        return (selection, slot, title, authored?.icon ?? RadialIcon(selection))
    }

    private func place(at origin: CGPoint, metrics: RadialMetrics, canAdvance: Bool) {
        let screen = NSScreen.screens.first { screen in screen.frame.contains(origin) }
        let size = configuration.canvasSize(for: metrics, looks: looks, pixelLength: 1 / (screen?.backingScaleFactor ?? 1))
        let profile = PanelProfile.hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(configuration.cornerRadius), interactive: canAdvance)
        switch panel.profile {
        case let current where current == profile: ()
        default: panel.applyProfile(profile)
        }
        panel.setHitRegion { point, bounds in canAdvance && hypot(point.x - bounds.midX, point.y - bounds.midY) <= metrics.commitRadius }
        panel.show(at: .frame(CGRect(origin: origin, size: .zero).insetBy(dx: -size.width / 2, dy: -size.height / 2)), referenceScreen: screen)
    }
}

@MainActor @Observable private final class RadialMenuModel { var shown: (id: UUID, menu: RadialMenuOverlay, accent: AdaptiveColor?)? }

private struct ObservedRadialMenu: View {
    @Environment(\.themeAccent) private var inheritedAccent
    @State private var entered: UUID?
    let model: RadialMenuModel

    var body: some View {
        model.shown.map { shown in
            shown.menu.entering(entered == shown.id ? 1 : 0).motionAnimation(.snappy, value: entered).id(shown.id).onChange(of: shown.id, initial: true) { entered = shown.id }.environment(
                \.themeAccent, shown.accent ?? inheritedAccent)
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

@MemberwiseInit(.public) public struct RadialMenuOverlay: View {
    struct Content {
        var isSelected: Bool
        var title: String
        var icon: RadialIcon?
        var slots: [Int: RadialIcon]
        var onTap: (@MainActor () -> Void)?
    }

    @Init(.ignore) @Environment(\.motionPolicy) private var motionPolicy
    @Init(.ignore) @Environment(\.theme) private var theme
    @Init(.ignore) @Environment(\.hairlineWidth) private var hairline
    @Init(.ignore) @Environment(\.pixelLength) private var pixelLength

    @Init(label: "_") public var state: RadialState
    public var metrics: RadialMetrics = .standard
    public var configuration: RadialMenuConfiguration = RadialMenuConfiguration()
    public var entrance: Double = 1
    public var looks: OverlayLooks = .standard
    public var onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)? = nil
    @Init(.ignore) private var content: Content? = nil

    public var body: some View {
        let content = content ?? described
        let drawn = drawn
        let size = drawn.canvasSize(for: metrics, looks: looks, pixelLength: pixelLength)
        let groups = state.groups(in: size, metrics: metrics, drawn, looks: looks, isSelected: content.isSelected, moves: motionPolicy.permitsMotion, pixelLength: pixelLength)
        ZStack {
            RegionSurface(groups, onPresentation: onPresentation).environment(\.layoutDirection, .leftToRight).frame(width: size.width, height: size.height).allowsHitTesting(false).accessibilityHidden(true)
            ring(content).allowsHitTesting(false).accessibilityHidden(true)
            switch content.onTap {
            case let advance?:
                Button(action: advance) { glyph(content).frame(width: 2 * metrics.commitRadius, height: 2 * metrics.commitRadius).contentShape(Circle()) }.buttonStyle(.plain).accessibilityLabel(
                    Text("Advance Window Action", bundle: .module)
                ).accessibilityValue(Text(content.title))
            case nil: glyph(content).accessibilityLabel(Text(content.title)).allowsHitTesting(false)
            }
        }.scaleEffect(CGFloat(drawn.entryScale) + (1 - CGFloat(drawn.entryScale)) * entrance).opacity(min(max(entrance, 0), 1))
    }

    private var drawn: RadialMenuConfiguration {
        var drawn = configuration.clamped
        drawn.borderWidth = drawn.borderWidth ?? hairline
        return drawn
    }

    private var described: Content {
        let slot = state.currentSlot.flatMap { slot in configuration.slots[slot] }
        let shown = state.currentSlot == nil ? configuration.center : slot
        let icons = configuration.labels == .hidden ? [:] : configuration.slots.filter { slot, _ in (0..<state.slotCount).contains(slot) }.compactMapValues { slot in slot.icon }
        return Content(isSelected: state.currentSlot != nil || configuration.center != nil, title: shown?.title ?? "", icon: shown?.icon, slots: icons)
    }

    func showing(_ content: Content) -> Self {
        var menu = self
        menu.content = content
        return menu
    }

    fileprivate func entering(_ share: Double) -> Self {
        var menu = self
        menu.entrance = share
        return menu
    }

    private func ring(_ content: Content) -> some View {
        let thickness = min(CGFloat(metrics.outerRadius), configuration.thickness)
        let radius = CGFloat(metrics.outerRadius) - thickness / 2
        return ZStack {
            ForEach(content.slots.keys.sorted(), id: \.self) { slot in
                let angle = metrics.sector(at: slot, count: state.slotCount).angle * (.pi / 180)
                content.slots[slot].map { icon in symbol(icon, side: thickness) }?.foregroundStyle(
                    content.isSelected && state.currentSlot == slot ? theme.colors.primary : theme.colors.secondary
                ).offset(x: sin(angle) * radius, y: -cos(angle) * radius)
            }
            content.isSelected && configuration.labels == .symbolsAndTitle
                ? Text(content.title).font(theme.typography.caption.weight(.medium)).foregroundStyle(theme.colors.primary).lineLimit(1).minimumScaleFactor(0.7).frame(
                    maxWidth: 2 * radius - thickness
                ).offset(y: metrics.commitRadius + theme.spacing.xs) : nil
        }
    }

    private func glyph(_ content: Content) -> some View {
        let side = min(theme.spacing.xl, metrics.outerRadius * 2)
        let isCentered = content.isSelected && state.currentSlot == nil
        return content.icon.map { icon in
            symbol(icon, side: side).contentTransition(.symbolEffect(.replace)).symbolEffect(.drawOn, isActive: isCentered && motionPolicy.permitsMotion).foregroundStyle(theme.colors.primary)
                .accessibilityLabel(Text(content.title))
        }
    }

    @ContentBuilder private func symbol(_ icon: RadialIcon, side: CGFloat) -> some View {
        switch icon {
        case .symbol(let name): Image(systemName: name).font(.system(size: side * configuration.glyphScaleRatio, weight: .semibold)).accessibilityHidden(true)
        case .region(let region):
            Canvas { context, size in
                let stroke = theme.spacing.xxs / 2
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: stroke, dy: stroke)
                let outline = Path(roundedRect: bounds, cornerRadius: theme.radii.control / 2)
                context.fill(Path { path in path.addRect(region.denormalized(in: bounds).intersection(bounds)) }, with: .foreground)
                context.stroke(outline, with: .foreground, lineWidth: stroke)
            }.frame(width: side, height: side * configuration.glyphScaleRatio)
        }
    }
}

private struct PlacedPart {
    let part: RadialMenuPart
    let regions: [effect_layer_region]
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
            frame, radii: .init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius), smoothness: 1 - eased,
            hole: half > 0 ? radii.lowerBound / half : 0, arc: arc, rounding: rounding)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RadialState {
    func groups(
        in size: CGSize, metrics: RadialMetrics, _ configuration: RadialMenuConfiguration, looks: OverlayLooks = .standard, isSelected: Bool = true, moves: Bool = true, pixelLength: CGFloat = 1
    ) -> [RegionGroup] {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let outer = CGFloat(metrics.outerRadius)
        let inner = configuration.fillRing ? 0 : max(0, outer - configuration.thickness)
        let shape = RadialShape(center: center, outer: outer, corner: min(configuration.cornerRadius, outer))
        let parted = configuration.slotGap > 0 || configuration.slotRounding > 0
        let flows = parted && configuration.slotFlow > 0
        let gap: Double = 360 * Double(configuration.slotGap) / (.pi * Double(outer + inner))
        let arc = { (slot: Int, gap: Double) -> (middle: Angle, width: Angle) in
            let sector = metrics.sector(at: slot, count: slotCount)
            return (.degrees(sector.angle - 90), .degrees(max(2 * sector.halfWidth - gap, 0)))
        }
        let sector = { (slot: Int, radii: ClosedRange<CGFloat>) in shape.band(radii, arc: arc(slot, flows ? 0 : gap), rounding: flows ? 0 : configuration.slotRounding) }
        let slots = Array(0..<slotCount)
        let ring: [effect_layer_region] = parted ? slots.map { slot in shape.band(inner...outer, arc: arc(slot, gap), rounding: configuration.slotRounding) } : [shape.band(inner...outer)]
        let isChosen = isSelected && !cancelled
        let lit = isChosen ? currentSlot : nil
        let near = min(max(inner, CGFloat(metrics.commitRadius)), outer)
        let step = { (index: Double) in CGFloat(metrics.innerRadius + index * metrics.ringStepWidth) }
        let resting = slots.filter { slot in slot != lit }.map { slot in PlacedPart(part: .slot(slot, isLit: false), regions: [sector(slot, near...outer)]) }
        let chosen = lit.map { slot -> [PlacedPart] in
            let whole = sector(slot, near...outer)
            let (first, last) = (max(step(Double(ringIndex)), near), min(step(Double(ringIndex) + 1), outer))
            let inUse = maxVisitedRing > 0 && first < last ? [PlacedPart(part: .step(ringIndex), regions: [sector(slot, first...last)])] : []
            let reached = min(Double(maxVisitedRing), ((metrics.outerRadius - metrics.innerRadius) / metrics.ringStepWidth).rounded(.up))
            let ticks = (0..<Int(max(reached, 0))).compactMap { index -> PlacedPart? in
                let radius = step(Double(index) + 1)
                let line = (radius - pixelLength / 2)...(radius + pixelLength / 2)
                return near < radius && radius < outer ? PlacedPart(part: .tick(index + 1), regions: [sector(slot, line)]) : nil
            }
            let ripples = moves && configuration.rippleAmplitude > 0 && configuration.rippleWidth > 0 && configuration.rippleCyclesPerSecond > 0
            let waves = ripples ? [PlacedPart(part: .waves(2 * metrics.outerRadius / metrics.ringStepWidth, toward: arc(slot, 0).middle), regions: [whole])] : []
            let place = CGPoint(x: center.x + accumulatedDelta.dx, y: center.y + accumulatedDelta.dy)
            let dot = effect_layer_region.ring(center: place, radii: 0...(2 * (configuration.borderWidth ?? pixelLength)))
            let pointer = (near...outer).contains(hypot(accumulatedDelta.dx, accumulatedDelta.dy)) ? [PlacedPart(part: .pointer, regions: [dot])] : []
            return [[PlacedPart(part: .slot(slot, isLit: true), regions: [whole])], inUse, ticks, waves, pointer].flatMap(\.self)
        }
        let disc = { (radius: Double) in effect_layer_region.ring(center: center, radii: 0...CGFloat(radius)) }
        let middle = isChosen && currentSlot == nil ? [PlacedPart(part: .center, regions: [disc(metrics.commitRadius)])] : []
        let hub = metrics.deadzoneRadius > 0 ? [PlacedPart(part: .hub, regions: [disc(metrics.deadzoneRadius)])] : []
        let styled = { (placed: PlacedPart) in
            looks.menu(placed.part, configuration).map { layer in RegionGroup(placed.regions, flow: placed.regions.count > 1 ? configuration.slotFlow : 0, layer: layer) }
        }
        let parts: [PlacedPart] = resting + (chosen ?? [])
        let marks = parts.flatMap(styled)
        let held: [RegionGroup] = flows && !marks.isEmpty ? [RegionGroup(ring, flow: configuration.slotFlow, layer: LayerBody(surface: nil)).holding(marks)] : marks
        let beneath: [RegionGroup] = styled(PlacedPart(part: .ring, regions: ring)) + held
        let covers = styled(PlacedPart(part: .cover, regions: ring))
        let glass = covers.firstIndex { cover in cover.layer.surface != nil }
        let covered: [RegionGroup] = covers.enumerated().map { index, cover in index == glass ? cover.holding(beneath) : cover }
        let shown: [[RegionGroup]] = [glass == nil ? beneath : [], covered, middle.flatMap(styled), hub.flatMap(styled)]
        return shown.flatMap(\.self)
    }
}
