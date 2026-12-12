internal import AppKit
internal import Interface
public import Color
public import CoreGraphics
internal import Effects
internal import Encoding
internal import QuartzCore
internal import ShaderLayout
internal import SwiftUI
internal import Tagged
public import Desktop
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct FocusBorderConfiguration: Codable, Equatable, Sendable {
    // --- [STROKE]

    public var style: FocusBorderStyle
    public var alignment: FocusBorderAlignment
    public var thickness: CGFloat
    public var glowRadius: CGFloat?
    public var cornerRadii: BezelRadii?
    public var primaryColor: PerceptualColor?
    public var secondaryColor: PerceptualColor?
    public var glowColor: PerceptualColor?
    public var hdrBoost: Float = 0.15
    public var sheenWidth: Float = 0.2
    public var animationSpeed: Float = 1
    public var softRim = false

    var outset: CGFloat {
        switch alignment {
        case .inside: 0
        case .center: thickness * 0.5
        case .outside: thickness
        }
    }

    var halo: CGFloat {
        switch (glowRadius, style) {
        case (let radius?, _): max(0, radius)
        case (nil, .glow), (nil, .breathingGlow): thickness * 3
        default: 0
        }
    }

    var margin: CGFloat { outset + halo * 3 }

    // --- [RAILS]

    public var tabbedRail = false
    public var stackedRail = false
    public var railWidth: Float = 3
    public var railOffset: Float = 0
    public var railSpan: Float = 0

    var rails: BorderFlags { (tabbedRail ? BorderFlags.tabbedRail : []).union(stackedRail ? .stackedRail : []) }

    // --- [PRESENTATION]

    public var fadeDuration: CFTimeInterval
    public var prefersLayer = true
    public var ignoresScreenCapture = true

    public init(style: FocusBorderStyle = .solid, alignment: FocusBorderAlignment = .outside, thickness: CGFloat = 1, glowRadius: CGFloat? = nil, fadeDuration: CFTimeInterval = 0.14) {
        self.style = style
        self.alignment = alignment
        self.thickness = thickness
        self.glowRadius = glowRadius
        self.fadeDuration = fadeDuration
    }

    // --- [LIMITS]

    mutating func clamp() {
        thickness = thickness.isFinite ? max(0, thickness) : 0
        glowRadius = glowRadius.flatMap { $0.isFinite ? max(0, $0) : nil }
        hdrBoost = hdrBoost.isFinite ? max(0, hdrBoost) : 0
        sheenWidth = min(1, max(0, sheenWidth))
        animationSpeed = animationSpeed.isFinite ? max(0, animationSpeed) : 0
        railWidth = railWidth.isFinite ? max(0, railWidth) : 0
        railOffset = railOffset.isFinite ? railOffset : 0
        railSpan = railSpan.isFinite ? max(0, railSpan) : 0
        fadeDuration = fadeDuration.isFinite ? max(0, fadeDuration) : 0
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class FocusBorderOverlayController {
    private var configuration: FocusBorderConfiguration
    private let capabilities: Set<OverlayCapability>
    private var drawsAsLayer: Bool {
        configuration.prefersLayer && capabilities.contains(.layerContext) && configuration.style == .solid && configuration.halo == 0
            && (configuration.rails.isEmpty || configuration.railSpan == 0)
    }
    private let panel: SurfacePanel<FocusBorderShaderView?>
    private var surface: OverlaySurface?
    private let outlineLayer = CAShapeLayer()

    var isVisible: Bool { surface != nil || panel.isPresented }

    init(
        configuration: FocusBorderConfiguration = FocusBorderConfiguration(), capabilities: Set<OverlayCapability> = OverlaySurface.capabilities,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() }, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live
    ) {
        self.configuration = configuration
        self.configuration.clamp()
        self.capabilities = capabilities
        self.panel = SurfacePanel(profile: .hudOverlay(), makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { FocusBorderShaderView?.none }
    }

    // --- [PRESENTATION]

    func configure(_ configuration: FocusBorderConfiguration) {
        switch configuration.ignoresScreenCapture != self.configuration.ignoresScreenCapture {
        case true: surface = nil
        case false: break
        }
        self.configuration = configuration
        self.configuration.clamp()
    }

    func show(_ window: WindowSnapshot, on connection: ServerConnection?, accent: PerceptualColor? = nil) throws(DomainError<WindowServerReason>) {
        let outline = window.frame.insetBy(dx: -configuration.margin, dy: -configuration.margin)
        let radii = configuration.cornerRadii ?? window.cornerRadii
        let visible = configuration.thickness > 0 && outline.isFiniteNonEmpty
        surface = visible && drawsAsLayer ? claimSurface(covering: outline, on: connection) : nil
        switch surface {
        case nil where !visible: panel.dismiss()
        case let surface?: try stroke(surface, radii: radii, above: window.id.rawValue, accent: accent)
        case nil:
            try present(
                FocusBorderShaderView(configuration: configuration, size: window.frame.size, cornerRadii: radii, accent: accent.map(AdaptiveColor.init(uniform:))), covering: outline, on: connection)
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

    private func stroke(_ surface: OverlaySurface, radii: BezelRadii, above windowID: CGWindowID, accent: PerceptualColor?) throws(DomainError<WindowServerReason>) {
        let outset = Double(configuration.outset)
        let outer = BezelRadii(
            topLeading: radii.topLeading + outset, topTrailing: radii.topTrailing + outset, bottomLeading: radii.bottomLeading + outset, bottomTrailing: radii.bottomTrailing + outset)
        let color = (configuration.primaryColor ?? accent)?.cgColor ?? NSColor.controlAccentColor.cgColor
        panel.dismiss(animated: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rimmed = surface.layer.applyRim(cornerRadii: outer, color: color, width: configuration.thickness, softRim: configuration.softRim)
        surface.layer.borderColor = color
        switch rimmed {
        case true: outlineLayer.removeFromSuperlayer()
        case false:
            let inset = configuration.thickness * 0.5
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: outer.topLeading, bottomLeadingRadius: outer.bottomLeading, bottomTrailingRadius: outer.bottomTrailing, topTrailingRadius: outer.topTrailing)
            outlineLayer.frame = surface.layer.bounds
            outlineLayer.path = shape.path(in: outlineLayer.bounds.insetBy(dx: inset, dy: inset)).cgPath
            outlineLayer.fillColor = nil
            outlineLayer.strokeColor = color
            outlineLayer.lineWidth = configuration.thickness
            _ = outlineLayer.superlayer === surface.layer ? nil : Optional(surface.layer).map { layer in layer.addSublayer(outlineLayer) }
        }
        CATransaction.commit()
        try surface.commit([.order(surface.windowID, relativeTo: windowID, placement: .above)])
    }

    private func fade(_ surface: OverlaySurface, to opacity: Float) {
        let animation = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        animation.fromValue = surface.layer.presentation()?.opacity ?? 1 - opacity
        CATransaction.begin()
        animation.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : configuration.fadeDuration
        CATransaction.setDisableActions(true)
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
    let accent: AdaptiveColor?

    var body: some View {
        HUDMetalCanvas(accent: accent) { _, context, budget in
            let primary = configuration.primaryColor?.linearDisplayP3SIMD4 ?? context.theme.accent
            let flags: BorderFlags = [configuration.rails, motionPolicy.permitsSpatialMotion && budget.permitsShaders ? [] : .reduceMotion, context.reduceTransparency ? .reduceTransparency : []]
            let border = FocusBorderInstance(
                bounds: CGRect(origin: CGPoint(x: configuration.margin, y: configuration.margin), size: size).overlayBounds, cornerRadii: cornerRadii.overlayRadii, primaryColor: primary,
                secondaryColor: configuration.secondaryColor?.linearDisplayP3SIMD4 ?? context.theme.selection, glowColor: configuration.glowColor?.linearDisplayP3SIMD4 ?? primary,
                thickness: Float(configuration.thickness), glowRadius: Float(configuration.halo), progress: 1, animationSpeed: configuration.animationSpeed, railOffset: configuration.railOffset,
                railSpan: configuration.railSpan, alignment: configuration.alignment.shaderValue, flags: flags)
            return [
                .focusBorders(
                    FocusBorderPassInput(
                        instances: [border], time: Float(context.time.truncatingRemainder(dividingBy: 3_600)), hdrBoost: configuration.hdrBoost, railWidth: configuration.railWidth,
                        sheenWidth: configuration.sheenWidth, style: configuration.style))
            ]
        }
    }
}
