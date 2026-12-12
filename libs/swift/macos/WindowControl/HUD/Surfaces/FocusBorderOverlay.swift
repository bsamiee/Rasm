internal import AppKit
internal import Appearance
internal import Color
internal import CoreGraphics
internal import Effects
internal import Errors
internal import Motion
internal import QuartzCore
internal import ShaderLayout
internal import SwiftUI
internal import Tagged
internal import WindowLayout
internal import WindowServer
internal import Windowing

// --- [MODELS] --------------------------------------------------------------------------

struct FocusBorderConfiguration: Equatable, Sendable {
    // --- [STROKE]

    var style = FocusBorderStyle.solid
    var alignment = FocusBorderAlignment.outside
    var thickness: CGFloat = 2.5
    var glowRadius: CGFloat = 0
    var cornerRadii: BezelRadii?
    var primaryColor: PerceptualColor?
    var secondaryColor: PerceptualColor?
    var glowColor: PerceptualColor?
    var hdrBoost: Float = 0.15
    var sheenWidth: Float = 0.2
    var animationSpeed: Float = 1
    var softRim = false

    var outset: CGFloat {
        switch alignment {
        case .inside: 0
        case .center: thickness * 0.5
        case .outside: thickness
        }
    }

    var margin: CGFloat { outset + glowRadius * 3 }

    // --- [RAILS]

    var rails: rasm_border_flags = []
    var railWidth: Float = 3
    var railOffset: Float = 0
    var railSpan: Float = 0

    // --- [PRESENTATION]

    var fadeDuration: CFTimeInterval = 0.14
    var prefersLayer = true
    var ignoresScreenCapture = true

    // --- [LIMITS]

    var clamped: Self {
        let halo: CGFloat =
            switch style {
            case .glow, .breathingGlow: 6
            case .solid, .rotatingGradient, .aurora, .sheen, .ring, .dashed, .cornerBrackets, .neonPulse, .liquidShimmer, .chromaticRim, .magneticSnap: 0
            }
        return Self(
            style: style, alignment: alignment, thickness: max(0.5, thickness), glowRadius: max(halo, glowRadius), cornerRadii: cornerRadii, primaryColor: primaryColor, secondaryColor: secondaryColor,
            glowColor: glowColor, hdrBoost: max(0, hdrBoost), sheenWidth: max(0.02, sheenWidth), animationSpeed: max(0, animationSpeed), softRim: softRim,
            rails: rails.intersection([.tabbed_rail, .stacked_rail]), railWidth: max(0, railWidth), railOffset: railOffset, railSpan: max(0, railSpan), fadeDuration: max(0, fadeDuration),
            prefersLayer: prefersLayer, ignoresScreenCapture: ignoresScreenCapture)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class FocusBorderOverlayController {
    private let configuration: FocusBorderConfiguration
    private let drawsAsLayer: Bool
    private let panel: SurfacePanel<FocusBorderShaderView?>
    private var surface: OverlaySurface?

    var isVisible: Bool { surface != nil || panel.isPresented }

    init(
        configuration: FocusBorderConfiguration = FocusBorderConfiguration(), capabilities: Set<OverlayCapability> = OverlaySurface.capabilities,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() }, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live
    ) {
        let clamped = configuration.clamped
        self.configuration = clamped
        self.drawsAsLayer = clamped.prefersLayer && capabilities.contains(.layerContext) && clamped.style == .solid && clamped.glowRadius == 0 && (clamped.rails.isEmpty || clamped.railSpan == 0)
        self.panel = SurfacePanel(archetype: .hud, profileOverride: .hudOverlay(), makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { FocusBorderShaderView?.none }
    }

    // --- [PRESENTATION]

    func show(_ window: WindowSnapshot, on connection: ServerConnection?) throws(DomainError<WindowServerReason>) {
        let outline = window.frame.insetBy(dx: -configuration.margin, dy: -configuration.margin)
        let radii = configuration.cornerRadii ?? window.cornerRadii
        surface = drawsAsLayer ? claimSurface(covering: outline, on: connection) : nil
        switch surface {
        case let surface?: try stroke(surface, radii: radii, above: window.id.rawValue)
        case nil: try present(FocusBorderShaderView(configuration: configuration, size: window.frame.size, cornerRadii: radii), covering: outline, on: connection)
        }
    }

    func hide() {
        surface.take().map { faded in fade(faded, to: 0) }
        panel.dismiss()
    }

    private func present(_ border: FocusBorderShaderView, covering outline: CGRect, on connection: ServerConnection?) throws(DomainError<WindowServerReason>) {
        panel.updateContent(border)
        panel.show(at: .frame(outline.applying(.quartzToAppKit)), size: outline.size)
        try panel.panelWindow.map { window throws(DomainError<WindowServerReason>) in
            window.sharingType = configuration.ignoresScreenCapture ? .none : .readOnly
            try CGWindowID(exactly: window.windowNumber).map { number throws(DomainError<WindowServerReason>) in
                try connection?.setWindowCaptureIgnored(configuration.ignoresScreenCapture, for: number)
            }
        }
    }

    // --- [LAYER]

    private func claimSurface(covering outline: CGRect, on connection: ServerConnection?) -> OverlaySurface? {
        surface.flatMap { held in (try? held.updateFrame(outline)).map { held } }
            ?? (try? OverlaySurface(frame: outline, connectionID: connection?.sharedConnectionID, ignoreForScreenCapture: configuration.ignoresScreenCapture)).map { created in
                fade(created, to: 1)
                return created
            }
    }

    private func stroke(_ surface: OverlaySurface, radii: BezelRadii, above windowID: CGWindowID) throws(DomainError<WindowServerReason>) {
        let outset = Double(configuration.outset)
        let outer = BezelRadii(
            topLeading: radii.topLeading + outset, topTrailing: radii.topTrailing + outset, bottomLeading: radii.bottomLeading + outset, bottomTrailing: radii.bottomTrailing + outset)
        let color = configuration.primaryColor?.cgColor ?? NSColor.controlAccentColor.cgColor
        panel.dismiss(animated: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rimmed = surface.layer.applyRim(cornerRadii: outer, color: color, width: configuration.thickness, softRim: configuration.softRim)
        surface.layer.borderColor = color
        (surface.layer.cornerRadius, surface.layer.borderWidth) =
            rimmed ? (0, 0) : ((outer.topLeading + outer.topTrailing + outer.bottomLeading + outer.bottomTrailing) * 0.25, configuration.thickness)
        CATransaction.commit()
        try surface.commit([.order(surface.windowID, relativeTo: windowID, placement: .above)])
    }

    private func fade(_ surface: OverlaySurface, to opacity: Float) {
        let animation = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        animation.fromValue = 1 - opacity
        CATransaction.begin()
        CATransaction.setAnimationDuration(configuration.fadeDuration)
        CATransaction.setCompletionBlock { withExtendedLifetime(surface) {} }
        surface.layer.opacity = opacity
        surface.layer.add(animation, forKey: animation.keyPath)
        CATransaction.commit()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct FocusBorderShaderView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let configuration: FocusBorderConfiguration
    let size: CGSize
    let cornerRadii: BezelRadii

    var body: some View {
        HUDMetalCanvas { _, context, budget in
            let primary = configuration.primaryColor?.linearDisplayP3SIMD4 ?? context.theme.accent
            let flags: rasm_border_flags = [
                configuration.rails, motionPolicy.permitsSpatialMotion && budget.permitsShaders ? [] : .reduce_motion, context.reduceTransparency ? .reduce_transparency : []
            ]
            let border = rasm_focus_border_instance(
                bounds: CGRect(origin: CGPoint(x: configuration.margin, y: configuration.margin), size: size).overlayBounds, corner_radii: cornerRadii.overlayRadii, primary_color: primary,
                secondary_color: configuration.secondaryColor?.linearDisplayP3SIMD4 ?? context.theme.selection, glow_color: configuration.glowColor?.linearDisplayP3SIMD4 ?? primary,
                thickness: Float(configuration.thickness), glow_radius: Float(configuration.glowRadius), progress: 1, animation_speed: configuration.animationSpeed,
                rail_offset: configuration.railOffset, rail_span: configuration.railSpan, alignment: configuration.alignment.shaderValue, flags: flags)
            return [
                .focusBorders(
                    FocusBorderPassInput(
                        instances: [border], time: Float(context.time.truncatingRemainder(dividingBy: 3_600)), hdrBoost: configuration.hdrBoost, railWidth: configuration.railWidth,
                        sheenWidth: configuration.sheenWidth, style: configuration.style))
            ]
        }
    }
}
