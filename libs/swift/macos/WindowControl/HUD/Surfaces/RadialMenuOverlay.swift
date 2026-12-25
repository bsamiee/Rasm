internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Effects
internal import Foundation
internal import Interface
internal import MemberwiseInit
internal import Observation
internal import OverlayLayout
internal import QuartzCore
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RadialMenuSlotDescriptor: Codable, Hashable, Sendable {
    public var systemImage: String
    public var title: String
}

@MemberwiseInit(.public) public struct RadialMenuConfiguration: Codable, Equatable, Sendable {
    public enum Labels: String, CaseIterable, Codable, Sendable {
        case hidden
        case symbols
        case symbolsAndTitle
    }

    static let minimumSegments: UInt32 = 3

    public var size: CGSize = .zero
    public var cornerRadius: CGFloat = 40
    public var thickness: CGFloat = 22
    public var borderWidth: CGFloat? = nil
    public var rimIntensity: Float = 0.45
    public var rippleAmplitude: Float = 0.35
    public var hdrBoost: Float = 0.15
    public var entryScale: Float = 0.84
    public var segmentCount: UInt32 = 48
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
        (value.cornerRadius, value.thickness, value.rimIntensity, value.rippleAmplitude, value.hdrBoost, value.glyphScaleRatio) = clampedHUDMetrics(
            cornerRadius, thickness, rimIntensity, rippleAmplitude, hdrBoost, glyphScaleRatio)
        value.borderWidth = borderWidth.flatMap { $0.isFinite ? max(0, $0) : nil }
        value.entryScale = entryScale.isFinite ? min(max(entryScale, 0), 1) : 1
        value.segmentCount = max(Self.minimumSegments, segmentCount)
        return value
    }

    func canvasSize(for metrics: RadialMetrics, pixelScale: CGFloat) -> CGSize {
        let pixelLength = 1 / (pixelScale.isFinite && pixelScale > 0 ? pixelScale : 1)
        let diameter = 2 * (metrics.outerRadius + (borderWidth ?? pixelLength) + 2 * pixelLength)
        return CGSize(width: max(diameter, size.width), height: max(diameter, size.height))
    }
}

@MainActor final class RadialMenuOverlayController {
    private var configuration: RadialMenuConfiguration
    private let onTap: @MainActor () -> Void
    private let model: RadialMenuModel
    private let panel: SurfacePanel<ObservedRadialMenu>
    private var invocation: (state: RadialState, selection: WindowCommand?, metrics: RadialMetrics, canAdvance: Bool, accent: AdaptiveColor?, commands: [Int: WindowCommand])?
    private var appeared: CFTimeInterval?
    private var placed: (origin: CGPoint, metrics: RadialMetrics, canAdvance: Bool)?
    private var label: (selection: WindowCommand?, slot: Int?, title: String, icon: RadialIcon)?

    init(
        configuration: RadialMenuConfiguration = RadialMenuConfiguration(), makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live, onTap: @escaping @MainActor () -> Void
    ) {
        let clamped = configuration.clamped
        self.configuration = clamped
        self.onTap = onTap
        let model = RadialMenuModel()
        self.model = model
        self.panel = SurfacePanel(
            profile: .hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(clamped.cornerRadius), interactive: true), makePanel: makePanel, spaceBinder: spaceBinder,
            presenter: presenter
        ) { ObservedRadialMenu(model: model) }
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
            let time = appeared ?? CACurrentMediaTime()
            appeared = time
            let current = label.flatMap { label in label.selection == selection && label.slot == state.currentSlot ? label : nil } ?? describe(selection, in: state.currentSlot)
            label = current
            let slots = configuration.labels == .hidden ? [:] : commands.filter { slot, _ in slot < state.slotCount }.mapValues { command in RadialIcon(command) }
            model.menu = RadialMenuOverlayView(
                state: state, metrics: metrics, selected: selection != nil, title: current.title, icon: current.icon, slots: slots, configuration: configuration, appeared: time, accent: accent,
                actionDiameter: metrics.commitRadius * 2, onTap: canAdvance ? onTap : nil)
            switch placed {
            case let placed? where placed == (state.origin, metrics, canAdvance) && panel.isPresented: ()
            case .some, nil:
                placed = (state.origin, metrics, canAdvance)
                place(at: state.origin.applying(.quartzToAppKit), metrics: metrics, canAdvance: canAdvance)
            }
        case (nil, _), (_, true):
            (appeared, placed, label) = (nil, nil, nil)
            panel.dismiss(animated: false)
            model.menu = nil
        }
    }

    private func describe(_ selection: WindowCommand?, in slot: Int?) -> (selection: WindowCommand?, slot: Int?, title: String, icon: RadialIcon) {
        let authored = selection.flatMap { _ in slot.map { slot in configuration.slots[slot] } ?? configuration.center }
        let icon = authored.flatMap { authored in NSImage(systemSymbolName: authored.systemImage, accessibilityDescription: nil).map { _ in RadialIcon.symbol(authored.systemImage) } }
        let title = authored?.title ?? selection.map { command in String(localized: command.title) } ?? String(localized: "No Window Action", bundle: .module)
        return (selection, slot, title, icon ?? RadialIcon(selection))
    }

    private func place(at origin: CGPoint, metrics: RadialMetrics, canAdvance: Bool) {
        let screen = NSScreen.screens.first { screen in screen.frame.contains(origin) }
        let size = configuration.canvasSize(for: metrics, pixelScale: screen?.backingScaleFactor ?? 1)
        let profile = PanelProfile.hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(configuration.cornerRadius), interactive: canAdvance)
        switch panel.profile {
        case let current where current == profile: ()
        default: panel.applyProfile(profile)
        }
        panel.setHitRegion { point, bounds in canAdvance && hypot(point.x - bounds.midX, point.y - bounds.midY) <= metrics.commitRadius }
        panel.show(at: .frame(CGRect(origin: origin, size: .zero).insetBy(dx: -size.width / 2, dy: -size.height / 2)), referenceScreen: screen)
    }
}

@MainActor @Observable private final class RadialMenuModel { var menu: RadialMenuOverlayView? }

private struct ObservedRadialMenu: View {
    let model: RadialMenuModel

    var body: some View { model.menu }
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

struct RadialMenuOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    let state: RadialState
    let metrics: RadialMetrics
    let selected: Bool
    let title: String
    let icon: RadialIcon
    let slots: [Int: RadialIcon]
    let configuration: RadialMenuConfiguration
    let appeared: CFTimeInterval
    let accent: AdaptiveColor?
    let actionDiameter: CGFloat
    let onTap: (@MainActor () -> Void)?

    @State private var hasEntered = false

    var body: some View {
        let spatial = motionPolicy.permitsMotion
        let spring = theme.motion.snappy
        ZStack {
            HUDMetalCanvas(cadence: spatial && (!hasEntered || configuration.rippleAmplitude > 0) ? .display : .demand, accent: accent) { viewport, context, budget in
                let elapsed = context.frameTiming.map { max(0, $0.presentationTimestamp - appeared) } ?? context.time
                let entry: Float? = (spatial && !budget.isPaused ? spring : nil).map { spring in
                    let progress: Double = spring.value(target: 1, time: elapsed)
                    return Float(min(1, max(0, progress)))
                }
                return [.radialMenu(state.uniforms(metrics: metrics, selected: selected, configuration: configuration, viewport: viewport, context: context, entry: entry))]
            }.allowsHitTesting(false).accessibilityHidden(true)
            ring.allowsHitTesting(false).accessibilityHidden(true)
            switch onTap {
            case let advance?:
                Button(action: advance) { glyph.frame(width: actionDiameter, height: actionDiameter).contentShape(Circle()) }.buttonStyle(.plain).accessibilityLabel(
                    Text("Advance Window Action", bundle: .module)
                ).accessibilityValue(Text(title))
            case nil: glyph.accessibilityLabel(Text(title)).allowsHitTesting(false)
            }
        }.task(id: appeared) {
            do {
                try await Task.sleep(for: .seconds(spring.settlingDuration))
                hasEntered = true
            } catch {}
        }
    }

    private var ring: some View {
        let radius: CGFloat = CGFloat(metrics.outerRadius) - configuration.thickness / 2
        return ZStack {
            ForEach(slots.keys.sorted(), id: \.self) { slot in
                let angle = metrics.sector(at: slot, count: state.slotCount).angle * (.pi / 180)
                slots[slot].map { icon in symbol(icon, side: configuration.thickness * configuration.glyphScaleRatio) }?.foregroundStyle(
                    selected && state.currentSlot == slot ? theme.colors.primary : theme.colors.secondary
                ).offset(x: sin(angle) * radius, y: -cos(angle) * radius)
            }
            selected && configuration.labels == .symbolsAndTitle
                ? Text(title).font(theme.typography.caption.weight(.medium)).foregroundStyle(theme.colors.primary).lineLimit(1).minimumScaleFactor(0.7).frame(
                    maxWidth: 2 * radius - configuration.thickness
                ).offset(y: actionDiameter / 2 + theme.spacing.xs) : nil
        }
    }

    private var glyph: some View {
        let side = min(theme.spacing.xl, metrics.outerRadius * 2)
        let isCentered = selected && state.currentSlot == nil
        return symbol(icon, side: side).contentTransition(.symbolEffect(.replace)).symbolEffect(.drawOn, isActive: isCentered && motionPolicy.permitsMotion).foregroundStyle(theme.colors.primary)
            .accessibilityLabel(Text(title))
    }

    @ContentBuilder private func symbol(_ icon: RadialIcon, side: CGFloat) -> some View {
        switch icon {
        case .symbol(let name): Image(systemName: name).font(.system(size: side * configuration.glyphScaleRatio, weight: .semibold))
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RadialState {
    func uniforms(metrics: RadialMetrics, selected: Bool, configuration: RadialMenuConfiguration, viewport: HUDOverlayViewport, context: EffectContext, entry: Float?) -> RadialMenuUniforms {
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
        let perimeter = max(Double(RadialMenuConfiguration.minimumSegments), Double(outer) * Double(viewport.pixelScale) * (2 * .pi)).rounded(.up)
        let segments = UInt32(exactly: perimeter).map { count in min(configuration.segmentCount, count) } ?? configuration.segmentCount
        let border = configuration.borderWidth.map(Float.init) ?? context.theme.hairlineWidth
        return RadialMenuUniforms(
            viewport: viewport.abi, primaryColor: context.theme.accent, secondaryColor: context.theme.selection, borderColor: context.theme.border, glowColor: context.theme.accent, center: center,
            pointer: pointer, sectorAxis: axis, sectorCosine: Float(cos(sector.halfWidth * (.pi / 180))), commitRadius: Float(metrics.commitRadius),
            time: Float(context.time.truncatingRemainder(dividingBy: 1)), progress: entry ?? 1, innerRadius: max(0, outer - Float(configuration.thickness)), outerRadius: outer,
            cornerRadius: min(Float(configuration.cornerRadius), outer), borderWidth: border, deadzoneRadius: Float(metrics.deadzoneRadius), ringStepWidth: Float(metrics.ringStepWidth),
            rimIntensity: configuration.rimIntensity, rippleAmplitude: configuration.rippleAmplitude, hdrBoost: configuration.hdrBoost, entryScale: configuration.entryScale,
            ringIndex: UInt32(clamping: ringIndex), maxVisitedRing: UInt32(clamping: maxVisitedRing), segmentCount: segments, flags: flags, ringOrigin: Float(metrics.innerRadius),
            lighting: (configuration.lighting ?? .init()).abi(ambient: 0.5))
    }
}
