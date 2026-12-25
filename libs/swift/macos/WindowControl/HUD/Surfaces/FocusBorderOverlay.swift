internal import AppKit
public import Color
public import CoreGraphics
public import Desktop
internal import Effects
internal import Interface
internal import OverlayLayout
internal import QuartzCore
internal import SwiftUI
internal import Tagged
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

public struct FocusBorderConfiguration: Codable, Equatable, Sendable {
    public struct DashPattern: Codable, Equatable, Sendable {
        public var periodInStrokeWidths: Float
        public var duty: Float

        public init(periodInStrokeWidths: Float = 6, duty: Float = 0.6) {
            self.periodInStrokeWidths = periodInStrokeWidths
            self.duty = duty
        }

        var resolved: SIMD2<Float> {
            let defaults = Self()
            let period = periodInStrokeWidths.isFinite && periodInStrokeWidths > 0 ? periodInStrokeWidths : defaults.periodInStrokeWidths
            return SIMD2(period, duty.isFinite ? min(1, max(0, duty)) : defaults.duty)
        }
    }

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
    public var cyclesPerSecond: Float?
    public var framesPerSecond: Float = 30
    public var phaseInTurns: Float?
    public var colorRamp: ColorGradient?
    public var dashPattern: DashPattern?
    public var haloThicknessMultiplier: CGFloat = 3
    public var haloExtentMultiplier: CGFloat = 3
    public var softRimThicknessMultiplier: CGFloat = 0.5
    public var softRim = false

    public var tabbedRail = false
    public var stackedRail = false
    public var railWidth: Float = 3
    public var railOffset: Float = 0
    public var railSpan: Float = 0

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
        case (nil, .glow), (nil, .breathingGlow): thickness * haloThicknessMultiplier
        default: 0
        }
    }

    fileprivate var rimRadius: CGFloat { softRim ? thickness * softRimThicknessMultiplier : 0 }

    var margin: CGFloat { outset + max(halo, rimRadius) * haloExtentMultiplier }

    var cycleRate: Float {
        let standard = style.defaultCyclesPerSecond
        return standard > 0 ? clampedHUDMetric(cyclesPerSecond ?? standard) : 0
    }

    var rampSamples: [SIMD4<Float>] {
        switch colorRamp {
        case let ramp? where !ramp.stops.isEmpty && style.defaultCyclesPerSecond > 0:
            let intervals = ramp.stops.count == 1 ? 0 : 64
            return (0...intervals).compactMap { index in
                ramp.color(at: Double(index) / Double(max(1, intervals))).map { color in
                    let rgba = color.linearRGBA(.displayP3)
                    return SIMD4(rgba.x * rgba.w, rgba.y * rgba.w, rgba.z * rgba.w, rgba.w)
                }
            }
        default: return []
        }
    }

    fileprivate var rails: BorderFlags {
        let requested: BorderFlags = [tabbedRail ? .tabbedRail : [], stackedRail ? .stackedRail : []]
        return railSpan > 0 && railWidth > 0 ? requested : []
    }

    fileprivate var transition: SurfaceTransitionConfiguration { SurfaceTransitionConfiguration(openDuration: fadeDuration, closeDuration: fadeDuration, closedScale: 1, curve: .easeInOut) }

    fileprivate func resolved(for window: WindowSnapshot) -> Self {
        var resolved = self
        switch (railSpan, tabbedRail, window.tabGroupID) {
        case (0, true, .some):
            resolved.stackedRail = false
            resolved.railSpan = 1 - railOffset
        default: ()
        }
        let start = min(max(railOffset, 0), 1)
        resolved.railSpan = max(0, min(railOffset + resolved.railSpan, 1) - start)
        resolved.railOffset = start
        return resolved
    }

    mutating func clamp() {
        (thickness, haloThicknessMultiplier, haloExtentMultiplier, softRimThicknessMultiplier, hdrBoost, animationSpeed, railWidth, railSpan, fadeDuration) = clampedHUDMetrics(
            thickness, haloThicknessMultiplier, haloExtentMultiplier, softRimThicknessMultiplier, hdrBoost, animationSpeed, railWidth, railSpan, fadeDuration)
        glowRadius = glowRadius.flatMap { $0.isFinite ? max(0, $0) : nil }
        sheenWidth = min(1, max(0, sheenWidth))
        railOffset = railOffset.isFinite ? railOffset : 0
        framesPerSecond = clampedHUDMetric(framesPerSecond, minimum: 1)
    }
}

@MainActor final class FocusBorderOverlayController {
    private let logger = Logger(subsystem: "WindowControl", category: "FocusBorder")
    private var configuration: FocusBorderConfiguration
    private let capabilities: Set<OverlayCapability>
    private let makeShaderPanel: (SurfaceTransitionConfiguration) -> SurfacePanel<FocusBorderShaderView?>
    private var panel: SurfacePanel<FocusBorderShaderView?>?
    private var surface: OverlaySurface?
    private var surfaceDisplay: Display.ID?
    private var ordered: (window: CGWindowID, stackingOrder: Int?, level: Int32?, panel: CGWindowID, ignoresScreenCapture: Bool)?
    private var drawn: (shape: FocusBorderShape, path: CGPath)?
    private var target: (window: WindowSnapshot, connection: ServerConnection?, accent: PerceptualColor?)?
    private var appearanceObservers: [NotificationCenter.ObservationToken] = []

    init(
        configuration: FocusBorderConfiguration = FocusBorderConfiguration(), capabilities: Set<OverlayCapability> = OverlaySurface.capabilities,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() }, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live
    ) {
        self.configuration = configuration
        self.configuration.clamp()
        self.capabilities = capabilities
        self.makeShaderPanel = { transition in
            SurfacePanel(profile: .hudOverlay(), transitionConfiguration: transition, makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { FocusBorderShaderView?.none }
        }
        let workspace = NSWorkspace.shared
        appearanceObservers = [
            workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSColor.self, for: .systemColorsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { [weak self] _ in self?.refreshAppearance() }
        ]
    }

    // --- [PRESENTATION]

    func configure(_ configuration: FocusBorderConfiguration) throws(WindowServerError) {
        let previousDuration = self.configuration.fadeDuration
        surface = (configuration.ignoresScreenCapture, configuration.softRim) == (self.configuration.ignoresScreenCapture, self.configuration.softRim) ? surface : nil
        self.configuration = configuration
        self.configuration.clamp()
        switch self.configuration.fadeDuration {
        case previousDuration: ()
        default: panel.take()?.dismiss(animated: false)
        }
        switch target {
        case let current?: try show(current.window, on: current.connection, accent: current.accent)
        case nil: ()
        }
    }

    func show(_ window: WindowSnapshot, on connection: ServerConnection?, accent: PerceptualColor? = nil) throws(WindowServerError) {
        target = (window, connection, accent)
        let configuration = self.configuration.resolved(for: window)
        let outline = window.frame.insetBy(dx: -configuration.margin, dy: -configuration.margin)
        let visibleOutline = configuration.thickness > 0 && window.frame.isFiniteNonEmpty && outline.isFiniteNonEmpty ? outline : nil
        switch visibleOutline {
        case let outline?:
            let radii = configuration.cornerRadii ?? window.cornerRadii
            let screen = NSScreen.screens.first { $0.cgDirectDisplayID == window.displayID.rawValue }
            let scale = screen?.backingScaleFactor ?? 1
            let tint = configuration.primaryColor ?? accent ?? PerceptualColor(cgColor: NSColor.controlAccentColor.cgColor)
            let level = connection?.window(id: window.id.rawValue, reading: [])?.level
            let drawsAsLayer = configuration.prefersLayer && capabilities.contains(.layerContext) && configuration.style == .solid && configuration.halo == 0 && configuration.rails.isEmpty
            let previous = surfaceDisplay == window.displayID ? surface : nil
            surface = drawsAsLayer ? claimSurface(previous, covering: outline, scale: scale, on: connection) : nil
            surfaceDisplay = surface == nil ? nil : window.displayID
            let stroked = surface.map { surface in
                Result { () throws(WindowServerError) in
                    switch surface === previous ? nil : surface {
                    case let fresh?: fresh.fade(to: 1, lasting: configuration.fadeDuration, from: 0)
                    case nil: ()
                    }
                    stroke(surface, configuration: configuration, radii: radii, accent: tint)
                    let layers: [WindowTransactionOperation] = level.map { [.level(surface.windowID, $0)] } ?? []
                    try surface.commit(layers + [.order(surface.windowID, relativeTo: window.id.rawValue, placement: .above)])
                }
            }
            switch stroked {
            case .success:
                ordered = nil
                panel?.dismiss(animated: false)
            case .failure, nil:
                surface = nil
                let pixel = 1 / scale
                let canvas = outline.insetBy(dx: -pixel, dy: -pixel).pixelAligned(scale: scale)
                let bounds = window.frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
                try present(
                    FocusBorderShaderView(configuration: configuration, bounds: bounds, cornerRadii: radii, tint: tint), covering: canvas, above: window.id.rawValue, level: level, screen: screen,
                    on: connection)
            }
        case nil:
            (surface, ordered) = (nil, nil)
            panel?.dismiss(animated: false)
        }
    }

    private func present(
        _ border: FocusBorderShaderView, covering outline: CGRect, above windowID: CGWindowID, level: Int32?, screen: NSScreen?, on connection: ServerConnection?
    ) throws(WindowServerError) {
        let panel = self.panel ?? makeShaderPanel(border.configuration.transition)
        self.panel = panel
        let profile = PanelProfile.hudOverlay(level: level.map { NSWindow.Level(rawValue: Int($0)) } ?? .floating)
        switch panel.profile {
        case let current where current == profile: ()
        default: panel.applyProfile(profile)
        }
        panel.updateContent(border)
        panel.show(at: .frame(outline.applying(.quartzToAppKit)), size: outline.size, referenceScreen: screen)
        switch panel.panelWindow.flatMap({ CGWindowID(exactly: $0.windowNumber) }) {
        case let number? where number != kCGNullWindowID && windowID != kCGNullWindowID:
            let next = (window: windowID, stackingOrder: target?.window.stackingOrder, level: level, panel: number, ignoresScreenCapture: configuration.ignoresScreenCapture)
            switch ordered {
            case let same? where same == next: ()
            case .some, nil:
                panel.order(.above, relativeTo: Int(windowID))
                try connection?.setWindowCaptureIgnored(configuration.ignoresScreenCapture, for: number)
                ordered = next
            }
        case .some, nil: ()
        }
    }

    func hide() {
        (target, ordered) = (nil, nil)
        surface.take()?.fade(to: 0, lasting: configuration.fadeDuration)
        surfaceDisplay = nil
        panel?.dismiss()
    }

    private func refreshAppearance() {
        switch target {
        case let current?:
            do throws(WindowServerError) { try show(current.window, on: current.connection, accent: current.accent) } catch {
                logger.debug("Focus border appearance refresh skipped: \(String(describing: error), privacy: .public)")
            }
        case nil: ()
        }
    }

    // --- [LAYER]

    private func claimSurface(_ previous: OverlaySurface?, covering outline: CGRect, scale: CGFloat, on connection: ServerConnection?) -> OverlaySurface? {
        let updated: OverlaySurface?
        switch previous {
        case let existing?:
            switch Result(catching: { () throws(WindowServerError) in try existing.updateFrame(outline, backingScale: scale) }) {
            case .success: updated = existing
            case .failure(let error):
                logger.debug("Focus border surface update failed: \(String(describing: error), privacy: .public)")
                updated = nil
            }
        case nil: updated = nil
        }
        switch updated {
        case let existing?: return existing
        case nil:
            switch Result(catching: { () throws(WindowServerError) in
                try OverlaySurface(frame: outline, connectionID: connection?.sharedConnectionID, backingScale: scale, ignoreForScreenCapture: configuration.ignoresScreenCapture)
            }) {
            case .success(let created): return created
            case .failure(let error):
                logger.debug("Focus border surface creation failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    private func stroke(_ surface: OverlaySurface, configuration: FocusBorderConfiguration, radii: BezelRadii, accent: PerceptualColor?) {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let rimRadius = reduceTransparency ? 0 : configuration.rimRadius
        let color =
            accent.map { tint in
                let rgb = tint.linear(.displayP3) * Double(1 + configuration.hdrBoost)
                let alpha = reduceTransparency && tint.alpha > 0 ? 1 : tint.alpha
                return PerceptualColor(gamut: .displayP3, linear: rgb, alpha: alpha, headroom: tint.headroom).cgColor
            } ?? NSColor.controlAccentColor.cgColor
        let thickness = configuration.thickness
        let outset = configuration.outset
        let outer = BezelRadii(
            topLeading: max(0, radii.topLeading + outset), topTrailing: max(0, radii.topTrailing + outset), bottomLeading: max(0, radii.bottomLeading + outset),
            bottomTrailing: max(0, radii.bottomTrailing + outset))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let appliedRim = !configuration.softRim && capabilities.contains(.layerRim) && surface.layer.applyRim(cornerRadii: outer, color: color, width: thickness)
        let previous = surface.layer.sublayers?.first as? CAShapeLayer
        switch appliedRim ? nil : previous ?? CAShapeLayer() {
        case nil: previous?.removeFromSuperlayer()
        case let outlineLayer?:
            let shape = FocusBorderShape(bounds: surface.layer.bounds.insetBy(dx: configuration.margin - outset, dy: configuration.margin - outset), radii: outer, thickness: thickness)
            let path = drawn.flatMap { drawn in drawn.shape == shape ? drawn.path : nil } ?? shape.path
            drawn = (shape, path)
            outlineLayer.frame = surface.layer.bounds
            outlineLayer.contentsScale = surface.layer.contentsScale
            outlineLayer.path = path
            outlineLayer.fillColor = color
            outlineLayer.shadowPath = rimRadius > 0 ? path : nil
            outlineLayer.shadowColor = color
            outlineLayer.shadowOffset = .zero
            outlineLayer.shadowRadius = rimRadius
            outlineLayer.shadowOpacity = rimRadius > 0 ? 1 : 0
            switch outlineLayer.superlayer {
            case nil: surface.layer.addSublayer(outlineLayer)
            case .some: ()
            }
        }
        CATransaction.commit()
    }
}

private struct FocusBorderShape: Equatable {
    let bounds: CGRect
    let radii: BezelRadii
    let thickness: CGFloat

    var path: CGPath {
        let inner = bounds.insetBy(dx: thickness, dy: thickness)
        return outline(in: bounds, inset: 0).subtracting(inner.isEmpty ? Path() : outline(in: inner, inset: thickness)).cgPath
    }

    private func outline(in bounds: CGRect, inset: CGFloat) -> Path {
        UnevenRoundedRectangle(
            topLeadingRadius: max(0, radii.bottomLeading - inset), bottomLeadingRadius: max(0, radii.topLeading - inset), bottomTrailingRadius: max(0, radii.topTrailing - inset),
            topTrailingRadius: max(0, radii.bottomTrailing - inset)
        ).path(in: bounds)
    }
}

struct FocusBorderShaderView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let configuration: FocusBorderConfiguration
    let bounds: CGRect
    let cornerRadii: BezelRadii
    let tint: PerceptualColor?

    var body: some View {
        let moves = motionPolicy.permitsMotion && configuration.animationSpeed > 0 && configuration.cycleRate > 0
        let ramp = configuration.rampSamples
        let rate = CAFrameRateRange(minimum: min(15, configuration.framesPerSecond), maximum: configuration.framesPerSecond, preferred: configuration.framesPerSecond)
        HUDMetalCanvas(
            configuration: MetalSurfaceConfiguration(preferredFrameRateRange: rate, drawableAccess: .renderAttachment), cadence: moves ? .display : .demand,
            accent: tint.map(AdaptiveColor.init(uniform:))
        ) { _, context, budget in
            let primary = tint?.linearRGBA(.displayP3) ?? context.theme.accent
            let motion: BorderFlags = motionPolicy.permitsMotion && !budget.isPaused ? [] : .reduceMotion
            let transparency: BorderFlags = context.reduceTransparency ? .reduceTransparency : []
            let border = FocusBorderInstance(
                bounds: bounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, primaryColor: primary,
                secondaryColor: configuration.secondaryColor?.linearRGBA(.displayP3) ?? context.theme.selection, glowColor: configuration.glowColor?.linearRGBA(.displayP3) ?? primary,
                thickness: Float(configuration.thickness), glowRadius: Float(configuration.halo), progress: 1, animationSpeed: configuration.animationSpeed, railOffset: configuration.railOffset,
                railSpan: configuration.railSpan, alignment: configuration.alignment.shaderValue, flags: [configuration.rails, motion, transparency])
            let rim =
                configuration.rimRadius > 0 && !context.reduceTransparency
                ? [
                    FocusBorderInstance(
                        bounds: border.bounds, cornerRadii: border.cornerRadii, primaryColor: .zero, secondaryColor: border.secondaryColor, glowColor: primary, thickness: border.thickness,
                        glowRadius: Float(configuration.rimRadius), progress: border.progress, animationSpeed: border.animationSpeed, railOffset: 0, railSpan: 0, alignment: border.alignment,
                        flags: motion)
                ] : []
            return [.focusBorders(FocusBorderPassInput(instances: rim + [border], time: Float(context.time), configuration: configuration, ramp: ramp))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlaySurface {
    fileprivate func fade(to opacity: Float, lasting duration: CFTimeInterval, from initial: Float? = nil) {
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? min(duration, Motion().reducedDuration) : duration
        let key = #keyPath(CALayer.opacity)
        let start = initial ?? layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = opacity
        switch duration {
        case let duration where duration > 0 && start != opacity:
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = start
            animation.toValue = opacity
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            CATransaction.setCompletionBlock(opacity == 0 ? { withExtendedLifetime(self) {} } : nil)
            layer.add(animation, forKey: key)
        default: layer.removeAnimation(forKey: key)
        }
        CATransaction.commit()
    }
}
