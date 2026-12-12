internal import AppKit
internal import Appearance
internal import CoreGraphics
internal import Effects
internal import Foundation
internal import Motion
internal import QuartzCore
internal import ShaderLayout
internal import SwiftUI
internal import WindowLayout
internal import WindowServer
internal import Windowing

// --- [MODELS] --------------------------------------------------------------------------

struct RadialMenuConfiguration: Equatable, Sendable {
    var size = CGSize(width: 180, height: 180)
    var cornerRadius: CGFloat = 40
    var thickness: CGFloat = 22
    var borderWidth: CGFloat = 1
    var rimIntensity: Float = 0.45
    var rippleAmplitude: Float = 0.35
    var hdrBoost: Float = 0.15
    var entryScale: Float = 0.84
    var segmentCount: UInt32 = 48
    var fillRing = false
    var symbol = "macwindow"

    var clamped: Self {
        Self(
            size: CGSize(width: max(64, size.width), height: max(64, size.height)), cornerRadius: min(max(cornerRadius, 30), 50), thickness: min(max(thickness, 10), 35),
            borderWidth: max(0, borderWidth), rimIntensity: max(0, rimIntensity), rippleAmplitude: max(0, rippleAmplitude), hdrBoost: max(0, hdrBoost), entryScale: min(max(entryScale, 0.1), 1),
            segmentCount: segmentCount, fillRing: fillRing, symbol: symbol)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class RadialMenuOverlayController {
    private static let titles = Dictionary(WindowCommandEntity.catalog.map { entity in (entity.command, entity.title) }, uniquingKeysWith: { first, _ in first })

    private let configuration: RadialMenuConfiguration
    private let onTap: @MainActor () -> Void
    private let panel: SurfacePanel<RadialMenuOverlayView?>
    private var appeared: CFTimeInterval = 0

    var isVisible: Bool { panel.isPresented }

    init(
        configuration: RadialMenuConfiguration = RadialMenuConfiguration(), makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live, onTap: @escaping @MainActor () -> Void
    ) {
        let clamped = configuration.clamped
        self.configuration = clamped
        self.onTap = onTap
        self.panel = SurfacePanel(
            archetype: .hud, profileOverride: .hudOverlay(level: .statusBar, glassStyle: .clear, cornerPolicy: .fixed(clamped.cornerRadius), interactive: true), makePanel: makePanel,
            spaceBinder: spaceBinder, presenter: presenter
        ) { RadialMenuOverlayView?.none }
    }

    func show(_ state: RadialState, selection: WindowCommand?, metrics: RadialMetrics) {
        appeared = panel.isPresented ? appeared : CACurrentMediaTime()
        panel.updateContent(
            RadialMenuOverlayView(
                state: state, metrics: metrics, centered: state.currentSlot == nil && selection != nil, title: selection.flatMap { command in Self.titles[command] } ?? "Window",
                configuration: configuration, appeared: appeared, onTap: onTap))
        panel.show(at: .frame(CGRect(origin: state.origin, size: .zero).insetBy(dx: -configuration.size.width / 2, dy: -configuration.size.height / 2).applying(.quartzToAppKit)))
    }

    func hide() { panel.dismiss() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RadialState {
    func uniforms(
        metrics: RadialMetrics, centered: Bool, configuration: RadialMenuConfiguration, viewport: HUDOverlayViewport, context: EffectContext, entry: Float?, time: Float
    ) -> rasm_radial_menu_uniforms {
        let center = SIMD2<Float>(Float(viewport.size.width), Float(viewport.size.height)) * 0.5
        let outer = min(Float(metrics.outerRadius), max(24, center.min() - Float(configuration.borderWidth) - 2))
        let deadzone = min(Float(metrics.deadzoneRadius), outer * 0.45)
        let angle = 2 * Double.pi * Double(currentSlot ?? 0) / Double(slotCount)
        let arc = Float(cos(Double.pi / Double(slotCount)))
        let pointer: SIMD2<Float> = center + SIMD2<Float>(Float(accumulatedDelta.dx), Float(accumulatedDelta.dy))
        let axis = SIMD2<Float>(Float(sin(angle)), Float(-cos(angle)))
        let flags: rasm_radial_menu_flags = [
            entry == nil ? .reduce_motion : [], context.reduceTransparency ? .reduce_transparency : [], currentSlot == nil ? [] : .has_selection, configuration.fillRing ? .fill_ring : [],
            centered ? .center_selected : []
        ]
        return rasm_radial_menu_uniforms(
            viewport: viewport.abi, primary_color: context.theme.accent, secondary_color: context.theme.selection, border_color: context.theme.border, glow_color: context.theme.accent, center: center,
            pointer: pointer, sector_axis: axis, sector_arc: SIMD2(arc * 0.96, arc), time: time, progress: entry ?? 1, inner_radius: max(deadzone, outer - Float(configuration.thickness)),
            outer_radius: outer, corner_radius: min(Float(configuration.cornerRadius), outer), border_width: Float(configuration.borderWidth), deadzone_radius: deadzone,
            ring_step_width: Float(metrics.ringStepWidth), rim_intensity: configuration.rimIntensity, ripple_amplitude: configuration.rippleAmplitude, hdr_boost: configuration.hdrBoost,
            entry_scale: configuration.entryScale, ring_index: UInt32(max(0, ringIndex)), max_visited_ring: UInt32(max(0, maxVisitedRing)), segment_count: configuration.segmentCount, flags: flags)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct RadialMenuOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    let state: RadialState
    let metrics: RadialMetrics
    let centered: Bool
    let title: String
    let configuration: RadialMenuConfiguration
    let appeared: CFTimeInterval
    let onTap: @MainActor () -> Void

    var body: some View {
        let spatial = motionPolicy.permitsSpatialMotion
        let spring = theme.motion.spring(for: .snappy)
        ZStack {
            HUDMetalCanvas { viewport, context, budget in
                let entry: Float? = (spatial && budget.permitsShaders ? spring : nil).map { entering in Float(min(1, max(0, entering.value(target: 1.0, time: max(0, context.time - appeared))))) }
                return [
                    .radialMenu(
                        state.uniforms(
                            metrics: metrics, centered: centered, configuration: configuration, viewport: viewport, context: context, entry: entry,
                            time: Float(context.time.truncatingRemainder(dividingBy: 3_600))))
                ]
            }
            Image(systemName: configuration.symbol).font(.system(size: 20, weight: .semibold)).foregroundStyle(theme.colors.primary).contentTransition(.symbolEffect(.replace)).symbolEffect(
                .drawOn, isActive: centered && spatial
            ).accessibilityLabel(Text(title))
        }.frame(width: configuration.size.width, height: configuration.size.height).contentShape(
            [.interaction, .focusEffect], RoundedRectangle(cornerRadius: configuration.cornerRadius, style: .continuous)
        ).onTapGesture { onTap() }.accessibilityAddTraits(.isButton)
    }
}
