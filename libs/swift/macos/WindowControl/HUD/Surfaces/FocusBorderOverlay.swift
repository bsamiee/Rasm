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
        configuration.prefersLayer && capabilities.contains(.layerContext) && configuration.style == .solid && configuration.halo == 0 && (configuration.rails.isEmpty || configuration.railSpan == 0)
    }
    private let panel: SurfacePanel<FocusBorderShaderView?>
    private var surface: OverlaySurface?
    private var surfaceDisplay: DisplayFrame.ID?
    private var target: (window: WindowSnapshot, connection: ServerConnection?, accent: PerceptualColor?)?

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

    func configure(_ configuration: FocusBorderConfiguration) throws(DomainError<WindowServerReason>) {
        surface = configuration.ignoresScreenCapture == self.configuration.ignoresScreenCapture ? surface : nil
        self.configuration = configuration
        self.configuration.clamp()
        _ = try target.map { target throws(DomainError<WindowServerReason>) in try show(target.window, on: target.connection, accent: target.accent) }
    }

    func show(_ window: WindowSnapshot, on connection: ServerConnection?, accent: PerceptualColor? = nil) throws(DomainError<WindowServerReason>) {
        target = (window, connection, accent)
        let outline = window.frame.insetBy(dx: -configuration.margin, dy: -configuration.margin)
        let visibleOutline = configuration.thickness > 0 && window.frame.isFiniteNonEmpty && outline.isFiniteNonEmpty ? outline : nil
        switch visibleOutline {
        case let outline?:
            let radii = configuration.cornerRadii ?? window.cornerRadii
            let screen = NSScreen.screens.first { $0.cgDirectDisplayID == window.displayID.rawValue }
            let tint = configuration.primaryColor ?? accent ?? PerceptualColor(cgColor: NSColor.controlAccentColor.cgColor)
            let level = connection?.window(id: window.id.rawValue, reading: [])?.level
            surface = surfaceDisplay == window.displayID ? surface : nil
            surface = drawsAsLayer ? claimSurface(covering: outline, scale: screen?.backingScaleFactor ?? 1, on: connection) : nil
            surfaceDisplay = surface == nil ? nil : window.displayID
            let stroked = surface.map { surface in Result { () throws(DomainError<WindowServerReason>) in try stroke(surface, radii: radii, above: window.id.rawValue, level: level, accent: tint) } }
            switch stroked {
            case .success: panel.dismiss(animated: false)
            case .failure, nil:
                surface = nil
                try present(
                    FocusBorderShaderView(configuration: configuration, size: window.frame.size, cornerRadii: radii, accent: tint.map(AdaptiveColor.init(uniform:))), covering: outline,
                    above: window.id.rawValue, level: level, screen: screen, on: connection)
            }
        case nil:
            surface = nil
            panel.dismiss(animated: false)
        }
    }

    func hide() {
        target = nil
        surface.take()?.fade(to: 0, lasting: configuration.fadeDuration)
        surfaceDisplay = nil
        panel.dismiss()
    }

    private func present(
        _ border: FocusBorderShaderView, covering outline: CGRect, above windowID: CGWindowID, level: Int32?, screen: NSScreen?, on connection: ServerConnection?
    ) throws(DomainError<WindowServerReason>) {
        let profile = PanelProfile.hudOverlay(level: level.map { NSWindow.Level(rawValue: Int($0)) } ?? .floating)
        _ = (profile != panel.profile ? profile : nil).map(panel.applyProfile)
        panel.updateContent(border)
        panel.show(at: .frame(outline.applying(.quartzToAppKit)), size: outline.size, referenceScreen: screen)
        _ = try panel.panelWindow.map { window throws(DomainError<WindowServerReason>) in
            window.sharingType = configuration.ignoresScreenCapture ? .none : .readOnly
            switch (CGWindowID(exactly: window.windowNumber), windowID) {
            case (let number?, 1...) where number != kCGNullWindowID:
                window.order(.above, relativeTo: Int(windowID))
                try connection?.setWindowCaptureIgnored(configuration.ignoresScreenCapture, for: number)
            default: break
            }
        }
    }

    // --- [LAYER]

    private func claimSurface(covering outline: CGRect, scale: CGFloat, on connection: ServerConnection?) -> OverlaySurface? {
        let updated = (try? surface?.updateFrame(outline, backingScale: scale)) != nil ? surface : nil
        let created =
            updated == nil ? try? OverlaySurface(frame: outline, connectionID: connection?.sharedConnectionID, backingScale: scale, ignoreForScreenCapture: configuration.ignoresScreenCapture) : nil
        created?.fade(to: 1, lasting: configuration.fadeDuration)
        return updated ?? created
    }

    private func stroke(_ surface: OverlaySurface, radii: BezelRadii, above windowID: CGWindowID, level: Int32?, accent: PerceptualColor?) throws(DomainError<WindowServerReason>) {
        let outset = Double(configuration.outset)
        let outer = BezelRadii(
            topLeading: radii.topLeading + outset, topTrailing: radii.topTrailing + outset, bottomLeading: radii.bottomLeading + outset, bottomTrailing: radii.bottomTrailing + outset)
        let color = accent?.cgColor ?? NSColor.controlAccentColor.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let appliedRim = surface.layer.applyRim(cornerRadii: outer, color: color, width: configuration.thickness, softRim: configuration.softRim)
        let shapeLayer = appliedRim ? nil : surface.layer.sublayers?.first as? CAShapeLayer ?? CAShapeLayer()
        _ = shapeLayer.map { outlineLayer in
            let inset = configuration.thickness * 0.5
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: max(0, outer.topLeading - inset), bottomLeadingRadius: max(0, outer.bottomLeading - inset), bottomTrailingRadius: max(0, outer.bottomTrailing - inset),
                topTrailingRadius: max(0, outer.topTrailing - inset))
            outlineLayer.frame = surface.layer.bounds
            outlineLayer.contentsScale = surface.layer.contentsScale
            outlineLayer.path = shape.path(in: outlineLayer.bounds.insetBy(dx: inset, dy: inset)).cgPath
            outlineLayer.fillColor = nil
            outlineLayer.strokeColor = color
            outlineLayer.lineWidth = configuration.thickness
        }
        surface.layer.sublayers = shapeLayer.map { [$0] }
        CATransaction.commit()
        let layers: [WindowTransactionOperation] = level.map { [.level(surface.windowID, $0)] } ?? []
        try surface.commit(layers + [.order(surface.windowID, relativeTo: windowID, placement: .above)])
    }
}

extension OverlaySurface {
    fileprivate func fade(to opacity: Float, lasting duration: CFTimeInterval) {
        let animation = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        animation.fromValue = layer.presentation()?.opacity ?? 1 - opacity
        CATransaction.begin()
        animation.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : duration
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { withExtendedLifetime(self) {} }
        layer.opacity = opacity
        layer.add(animation, forKey: animation.keyPath)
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
