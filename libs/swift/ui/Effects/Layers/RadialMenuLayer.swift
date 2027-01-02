internal import Algorithms
internal import Color
internal import Containers
public import CoreGraphics
internal import Desktop
internal import EffectsLayout
public import Foundation
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RadialMenuLayer<ID: Hashable & Codable & Sendable>: View {
    @Init(.ignore) @Environment(\.theme) private var theme
    @Init(.ignore) @Environment(\.hairlineWidth) private var hairline
    @Init(.ignore) @Environment(\.layoutDirection) private var writingDirection
    @Init(.ignore) @Environment(\.themeAccent) private var inheritedAccent
    @Init(.ignore) @Environment(\.motionPolicy) private var motion

    @Init(.public) private let tracking: RadialMenuSession<ID>.Tracking
    @Init(.public) private let configuration: RadialMenuConfiguration<ID, OverlayLighting>
    @Init(.public) private let size: CGSize
    @Init(.public) private let pixelLength: CGFloat
    @Init(.public) private let isSelected: Bool
    @Init(.public) private let invocation: UUID?
    @Init(.public) private let accent: AdaptiveColor?
    @Init(.public) private let layers: @Sendable (RadialMenuPart<ID>, RadialMenuStyle.Sectors, OverlayLighting?) -> [LayerBody]
    @Init(.public) private let label: @MainActor (ID?) -> RadialMenuLabel?
    @Init(.public) private let activate: @MainActor (ID) -> Void
    @Init(.public) private let center: (title: Text, action: @MainActor () -> Void)?

    public var body: some View {
        let style = configuration.sectors(in: theme, hairline: hairline)
        let direction = theme.radialMenu.layoutDirection ?? writingDirection
        let active = isSelected || tracking.selected?.hasSubmenu == true
        let groups = tracking.groups(in: size, style: style, isSelected: active, moves: motion.permitsMotion, pixelLength: pixelLength) { layers($0, style, configuration.lighting) }
        RadialMenuOverlay(
            tracking: tracking, isSelected: active, label: { id in configuration.label(for: id, fallback: label(id)) }, activate: activate, center: center,
            background: RegionSurface(groups).frame(width: size.width, height: size.height).scaleEffect(x: direction == .rightToLeft ? -1 : 1, y: 1)
        ).id(invocation).environment(\.layoutDirection, direction).environment(\.themeAccent, accent ?? inheritedAccent).theme { $0.radialMenu.sectors = style }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RadialMenuStyle.Sectors {
    public func defaultLayers<ID>(of part: RadialMenuPart<ID>, lighting: OverlayLighting? = nil) -> [LayerBody] {
        let light = lighting ?? OverlayLighting()
        let width = borderWidth ?? 1
        let mark = { (strength: Float) in [LayerBody(surface: nil, styles: [.fill(.theme(.primary), opacity: strength)])] }
        return switch part {
        case .ring: [LayerBody(surface: nil, styles: [.fill(.theme(.selected)), .stroke(.wash(toward: light.angle), color: .theme(.accent))])]
        case .slot(_, isLit: false): []
        case .slot(_, isLit: true): [LayerBody(surface: nil, styles: [.fill(.theme(.accent), opacity: 1 + hdrBoost)])]
        case .step: mark(stepStrength)
        case .tick: mark(tickStrength)
        case .ripple(let count, let heading):
            [
                LayerBody(
                    surface: nil,
                    styles: [.stroke(.waves(count, toward: heading, softness: rippleWidth, cyclesPerSecond: Double(rippleCyclesPerSecond)), color: .theme(.primary), opacity: rippleAmplitude)])
            ]
        case .pointer: mark(pointerStrength)
        case .backdrop:
            [
                LayerBody(
                    surface: light.glass(thickness: glassThickness ?? (light.surface == nil ? Float(thickness) * glassThicknessRatio : nil), strength: rimIntensity),
                    styles: [.stroke(.lit(from: light.angle, shade: light.shade(or: shade), thickness: width, side: -1), opacity: rimIntensity)])
            ]
        case .centerOutline: [LayerBody(surface: nil, styles: [.stroke(RegionLine(thickness: width))])]
        case .center: [LayerBody(surface: nil, styles: [.fill(.theme(.accent))])]
        }
    }

    public func canvasSize<ID>(for tracking: RadialMenuSession<ID>.Tracking, pixelLength: CGFloat, overscan: CGFloat = 0, layers: (RadialMenuPart<ID>) -> [LayerBody]) -> CGSize {
        let sectors = tracking.allSectors
        let metrics = tracking.metrics
        let reach = tracking.extent
        let ring = effect_layer_region.ring(center: .zero, radii: 0...reach)
        let context = EffectContext.idle.with { $0.pixelLength = pixelLength }
        let count = metrics.visibleSteps
        func spread(of part: RadialMenuPart<ID>) -> CGFloat { layers(part).lazy.map { layer in RegionGroup(ring, layer: layer).spread(in: context) }.max() ?? 0 }
        let base = max(spread(of: .ring), spread(of: .backdrop), spread(of: .centerOutline), spread(of: .center))
        let pointer = spread(of: .pointer) + pointerRadius(pixelLength: pixelLength)
        let steps = (0..<count).reduce(CGFloat.zero) { widest, index in max(widest, spread(of: .step(index)), spread(of: .tick(index + 1))) }
        let spreadRadius = sectors.reduce(max(base, pointer, steps)) { widest, sector in
            let waves = count > 0 ? spread(of: .ripple(2 * metrics.outerRadius / metrics.ringStepWidth, toward: .degrees(sector.angle - 90))) : 0
            return max(widest, waves, spread(of: .slot(sector.id, isLit: false)), spread(of: .slot(sector.id, isLit: true)))
        }
        let diameter = 2 * (reach + spreadRadius + overscan)
        return CGSize(width: max(diameter, size.width), height: max(diameter, size.height))
    }
}

extension RadialMenuSession.Tracking {
    public func groups(
        in size: CGSize, style configuration: RadialMenuStyle.Sectors, isSelected: Bool = true, moves: Bool = true, pixelLength: CGFloat = 1, layers: (RadialMenuPart<ID>) -> [LayerBody]
    ) -> [RegionGroup] {
        let sectors = self.sectors
        func styled(_ part: RadialMenuPart<ID>, _ regions: [effect_layer_region]) -> [RegionGroup] {
            layers(part).map { layer in RegionGroup(regions, flow: regions.count > 1 ? configuration.mergeDistance : 0, layer: layer) }
        }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let outer = CGFloat(metrics.outerRadius)
        let inner = configuration.fillRing ? 0 : max(0, outer - configuration.thickness)
        func shape(_ radii: ClosedRange<CGFloat>, arc: (middle: Angle, width: Angle)? = nil, rounding: CGFloat = 0) -> effect_layer_region {
            effect_layer_region(center, outer, min(configuration.cornerRadius, outer), radii, arc, rounding)
        }
        let parted = configuration.slotSpacing > 0 || configuration.slotCornerRadius > 0 || !metrics.rings.isEmpty
        let flows = parted && configuration.mergeDistance > 0
        let gap: Double = 360 * Double(configuration.slotSpacing) / (.pi * Double(outer + inner))
        let arc = { (sector: RadialSector<ID>, gap: Double) -> (middle: Angle, width: Angle) in (.degrees(sector.angle - 90), .degrees(max(2 * sector.halfWidth - gap, 0))) }
        func sector(_ slot: RadialSector<ID>, _ radii: ClosedRange<CGFloat>) -> effect_layer_region {
            shape(radii, arc: arc(slot, flows ? 0 : gap), rounding: flows ? 0 : configuration.slotCornerRadius)
        }
        let isRoot = { (sector: RadialSector<ID>) in CGFloat(sector.band.upperBound) <= outer }
        let near = min(max(inner, CGFloat(metrics.commitRadius)), outer)
        let extent = { (sector: RadialSector<ID>) in isRoot(sector) && metrics.rings.isEmpty ? near...outer : CGFloat(sector.band.lowerBound)...CGFloat(sector.band.upperBound) }
        let (children, roots) = sectors.partitioned(by: isRoot)
        let base = parted ? roots.map { slot in shape(metrics.rings.isEmpty ? inner...outer : extent(slot), arc: arc(slot, gap), rounding: configuration.slotCornerRadius) } : [shape(inner...outer)]
        let ring = base + children.map { slot in shape(extent(slot), arc: arc(slot, gap), rounding: configuration.slotCornerRadius) }
        let disc = { (point: CGPoint, radius: CGFloat) in effect_layer_region.ring(center: point, radii: 0...radius) }
        let isChosen = isSelected && !isCancelled
        let lit = isChosen ? selected : nil
        let step = { (index: Double) in CGFloat(metrics.innerRadius + index * metrics.ringStepWidth) }
        let resting: [RegionGroup] = sectors.filter { $0.id != lit?.id }.flatMap { slot in styled(.slot(slot.id, isLit: false), [sector(slot, extent(slot))]) }
        let chosen = lit.map { slot -> [RegionGroup] in
            let band = extent(slot)
            let whole = sector(slot, band)
            let selected = styled(.slot(slot.id, isLit: true), [whole])
            let (first, last) = (max(step(Double(ringIndex)), band.lowerBound), min(step(Double(ringIndex) + 1), band.upperBound))
            let inUse = isRoot(slot) && maxVisitedRing > 0 && first < last ? styled(.step(ringIndex), [sector(slot, first...last)]) : []
            let visibleSteps = metrics.visibleSteps
            let count = isRoot(slot) ? min(max(0, maxVisitedRing), visibleSteps) : 0
            let ticks = (0..<count).flatMap { index -> [RegionGroup] in
                let radius = step(Double(index) + 1)
                let line = (radius - pixelLength / 2)...(radius + pixelLength / 2)
                return band.lowerBound < radius && radius < band.upperBound ? styled(.tick(index + 1), [sector(slot, line)]) : []
            }
            let ripples = moves && visibleSteps > 0 && configuration.rippleAmplitude > 0 && configuration.rippleWidth > 0 && configuration.rippleCyclesPerSecond > 0
            let waves = ripples ? styled(.ripple(2 * metrics.outerRadius / metrics.ringStepWidth, toward: arc(slot, 0).middle), [whole]) : []
            let place = CGPoint(x: center.x + accumulatedDelta.dx, y: center.y + accumulatedDelta.dy)
            let dot = disc(place, configuration.pointerRadius(pixelLength: pixelLength))
            let pointer = band.contains(hypot(accumulatedDelta.dx, accumulatedDelta.dy)) ? styled(.pointer, [dot]) : []
            return [selected, inUse, ticks, waves, pointer].flatMap(\.self)
        }
        let marks: [RegionGroup] = resting + (chosen ?? [])
        let middle = isChosen && isCentered ? styled(.center, [disc(center, metrics.commitRadius)]) : []
        let outline = metrics.deadzoneRadius > 0 ? styled(.centerOutline, [disc(center, metrics.deadzoneRadius)]) : []
        let held: [RegionGroup] = flows && !marks.isEmpty ? [RegionGroup(ring, flow: configuration.mergeDistance, layer: LayerBody(surface: nil)).holding(marks)] : marks
        let beneath: [RegionGroup] = styled(.ring, ring) + held
        let covers = styled(.backdrop, ring)
        let glass = covers.firstIndex { cover in cover.layer.surface != nil }
        let covered: [RegionGroup] = covers.enumerated().map { index, cover in index == glass ? cover.holding(beneath) : cover }
        return [glass == nil ? beneath : [], covered, middle, outline].flatMap(\.self)
    }
}

extension effect_layer_region {
    fileprivate init(_ center: CGPoint, _ outer: CGFloat, _ corner: CGFloat, _ radii: ClosedRange<CGFloat>, _ arc: (middle: Angle, width: Angle)?, _ rounding: CGFloat) {
        let half = radii.upperBound
        let share = (2 * corner / outer - 1).unitClamped
        let eased: CGFloat = share * share * (3 - 2 * share)
        let (frame, radius) = (CGRect(x: center.x - half, y: center.y - half, width: 2 * half, height: 2 * half), corner * half / outer)
        self.init(
            frame, radii: .init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius), smoothness: 1 - eased, hole: half > 0 ? radii.lowerBound / half : 0, arc: arc,
            rounding: rounding)
    }
}
