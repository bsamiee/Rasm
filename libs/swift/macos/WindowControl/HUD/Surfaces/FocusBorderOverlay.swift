internal import Algorithms
internal import AppKit
public import Color
public import CoreGraphics
public import Desktop
internal import Effects
internal import Interface
internal import MemberwiseInit
internal import OverlayLayout
internal import QuartzCore
internal import SwiftUI
internal import Tagged
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FocusBorderConfiguration: Codable, Equatable, Sendable {
    @MemberwiseInit(.public) public struct DashPattern: Codable, Equatable, Sendable {
        public var periodInStrokeWidths: Float = 6
        public var duty: Float = 0.6

        var resolved: SIMD2<Float> {
            let defaults = Self()
            let period = periodInStrokeWidths.isFinite && periodInStrokeWidths > 0 ? periodInStrokeWidths : defaults.periodInStrokeWidths
            return SIMD2(period, duty.isFinite ? min(1, max(0, duty)) : defaults.duty)
        }
    }

    public var style: FocusBorderStyle = .solid
    public var alignment: FocusBorderAlignment = .outside
    public var thickness: CGFloat = 1
    public var glowRadius: CGFloat? = nil
    public var cornerRadii: BezelRadii? = nil
    public var primaryColor: PerceptualColor? = nil
    public var secondaryColor: PerceptualColor? = nil
    public var glowColor: PerceptualColor? = nil
    public var hdrBoost: Float = 0.15
    public var sheenWidth: Float = 0.2
    public var animationSpeed: Float = 1
    public var cyclesPerSecond: Float? = nil
    public var framesPerSecond: Float = 30
    public var phaseInTurns: Float? = nil
    public var colorRamp: ColorGradient? = nil
    public var dashPattern: DashPattern? = nil
    public var haloThicknessMultiplier: CGFloat = 3
    public var haloExtentMultiplier: CGFloat = 3
    public var softRimThicknessMultiplier: CGFloat = 0.5
    public var softRim = false

    public var tabbedRail = false
    public var stackedRail = false
    public var railWidth: Float = 3
    public var railOffset: Float = 0
    public var railSpan: Float = 0

    public var fadeDuration: CFTimeInterval = 0.14
    public var prefersLayer = true
    public var ignoresScreenCapture = true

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
        case (nil, .glow), (nil, .breathingGlow), (nil, .neonPulse): thickness * haloThicknessMultiplier
        default: 0
        }
    }

    fileprivate var rimRadius: CGFloat { softRim ? thickness * softRimThicknessMultiplier : 0 }

    var margin: CGFloat { outset + max(halo, rimRadius) * haloExtentMultiplier }

    var cycleRate: Float {
        let standard = style.defaultCyclesPerSecond
        return standard > 0 ? clampedHUDMetric(cyclesPerSecond ?? standard) : 0
    }

<<<<<<< rebuild
    func tones(from primary: SIMD4<Float>, to secondary: SIMD4<Float>, samples: Int = 64) -> [(color: SIMD4<Float>, location: Double)] {
        let tone = { (level: Double) -> SIMD4<Float> in
            let blended = primary + (secondary - primary) * Float(level)
            return colorRamp?.color(at: level)?.linearRGBA(.displayP3) ?? SIMD4(blended.x, blended.y, blended.z, 1)
        }
        return (0...samples).map { index in
            let share = Double(index) / Double(samples)
            switch style {
            case .sheen:
                let offset = 2 * share - 1
                let distance = abs(offset)
                return (tone(1 - distance * distance * (3 - 2 * distance)), 0.5 + offset * Double(max(sheenWidth, .leastNormalMagnitude)) / 8.0.squareRoot() / 2)
            case .aurora where colorRamp == nil:
                let swing = { (channel: Double) in Float(0.5 - 0.5 * cos(2 * .pi * (share - channel / 3))) }
                let wave = SIMD4(swing(0), swing(1), swing(2), 1)
                let mixed = primary + (wave - primary) * 0.55
                return (SIMD4(mixed.x, mixed.y, mixed.z, 1), share)
            case .aurora: return (tone(1 - share), share)
            default: return (tone(0.5 - 0.5 * cos(2 * .pi * share)), share)
            }
        }
    }

    var turnsPerSecond: Double { Double(cycleRate) * Double(animationSpeed) }

    func time(at timestamp: Double) -> Float { turnsPerSecond > 0 ? Float((timestamp * turnsPerSecond).truncatingRemainder(dividingBy: 1) / turnsPerSecond) : 0 }

||||||| base
=======
    var look: BorderLook {
        var look = style.look
        switch style {
        case .sheen: (look.rise, look.fall) = (sheenWidth / 2, sheenWidth / 2)
        case .dashed:
            let dash = (dashPattern ?? .init()).resolved
            (look.period, look.hold) = (dash.x, dash.y)
        default: ()
        }
        return look
    }

>>>>>>> shaders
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

    fileprivate var rails: OverlayFlags {
        let requested: OverlayFlags = [tabbedRail ? .tabbedRail : [], stackedRail ? .stackedRail : []]
        return railSpan > 0 && railWidth > 0 ? requested : []
    }

    var fitsLayer: Bool {
        switch style {
        case .solid: prefersLayer && halo == 0 && rails.isEmpty
        case .rotatingGradient, .aurora, .sheen: prefersLayer && halo == 0 && rails.isEmpty && !softRim
        case .ring, .glow, .dashed, .breathingGlow, .cornerBrackets, .neonPulse, .liquidShimmer, .chromaticRim, .magneticSnap: false
        }
    }

    func strips(of canvas: CGSize, around bounds: CGRect, radii: BezelRadii) -> [CGRect] {
        let area = CGRect(origin: .zero, size: canvas)
        let rail: CGFloat = max(thickness, CGFloat(railWidth) + thickness / 2)
        let glow: CGFloat = max(halo, rimRadius) * haloExtentMultiplier
        let inward = rail + glow
        let corner = max(0, radii.topLeading, radii.topTrailing, radii.bottomLeading, radii.bottomTrailing) / 2
        let hole = bounds.insetBy(dx: inward + corner + 2, dy: inward + corner + 2).integral.intersection(area)
        return hole.isFiniteNonEmpty
            ? [
                CGRect(x: 0, y: 0, width: area.width, height: hole.minY), CGRect(x: 0, y: hole.maxY, width: area.width, height: area.maxY - hole.maxY),
                CGRect(x: 0, y: hole.minY, width: hole.minX, height: hole.height), CGRect(x: hole.maxX, y: hole.minY, width: area.maxX - hole.maxX, height: hole.height)
            ].filter(\.isFiniteNonEmpty) : [area]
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
    private let makeShaderPanel: (SurfaceTransitionConfiguration) -> SurfacePanel<FocusBorderShaderView>
    private var panel: SurfacePanel<FocusBorderShaderView>?
    private var surface: OverlaySurface?
    private var surfaceDisplay: Display.ID?
    private var ordered: (window: CGWindowID, stackingOrder: Int?, level: Int32?, panel: CGWindowID, ignoresScreenCapture: Bool)?
    private var drawn: (shape: FocusBorderShape, path: CGPath)?
    private var sweep: (value: FocusBorderSweep, layer: FocusBorderSweepLayer)?
    private var target: (window: WindowSnapshot, connection: ServerConnection?, accent: PerceptualColor?)?
    private var appearanceObservers: [NotificationCenter.ObservationToken] = []

    init(configuration: FocusBorderConfiguration = FocusBorderConfiguration(), capabilities: Set<OverlayCapability> = OverlaySurface.capabilities, host: PanelHost = .live) {
        self.configuration = configuration
        self.configuration.clamp()
        self.capabilities = capabilities
        self.makeShaderPanel = { transition in SurfacePanel(profile: .hudOverlay(), transitionConfiguration: transition, host: host) }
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
        surface =
            (configuration.ignoresScreenCapture, configuration.softRim, configuration.style) == (self.configuration.ignoresScreenCapture, self.configuration.softRim, self.configuration.style)
            ? surface : nil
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
            let level = (try? connection?.window(id: window.id.rawValue, reading: []))?.level
            let drawsAsLayer = configuration.fitsLayer && capabilities.contains(.layerContext)
            let previous = surfaceDisplay == window.displayID ? surface : nil
            surface = drawsAsLayer ? claimSurface(previous, covering: outline, scale: scale, on: connection) : nil
            surfaceDisplay = surface == nil ? nil : window.displayID
            let stroked = surface.map { surface in
                Result { () throws(WindowServerError) in
                    switch surface === previous {
                    case false: surface.fade(to: 1, lasting: configuration.fadeDuration, from: 0)
                    case true: ()
                    }
                    switch configuration.style {
                    case .solid: stroke(surface, configuration: configuration, radii: radii, accent: tint)
                    default: turn(surface, configuration: configuration, radii: radii, primary: tint, accent: accent)
                    }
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
                    FocusBorderShaderView(configuration: configuration, canvas: canvas.size, bounds: bounds, cornerRadii: radii, tint: tint), covering: canvas, above: window.id.rawValue, level: level,
                    screen: screen, on: connection)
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
        panel.show(at: .frame(outline.applying(.quartzToAppKit)), size: outline.size, referenceScreen: screen) { border }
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

    private func turn(_ surface: OverlaySurface, configuration: FocusBorderConfiguration, radii: BezelRadii, primary: PerceptualColor?, accent: PerceptualColor?) {
        let workspace = NSWorkspace.shared
        var environment = EnvironmentValues()
        environment.themeAccent = accent.map(AdaptiveColor.init(uniform:))
        environment.colorScheme = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        let theme = environment.theme.colors.resolved(in: environment)
        let window = surface.layer.bounds.insetBy(dx: configuration.margin, dy: configuration.margin)
        let shape = FocusBorderShape(bounds: window.insetBy(dx: -configuration.outset, dy: -configuration.outset), radii: radii.expanded(by: configuration.outset), thickness: configuration.thickness)
        let next = FocusBorderSweep(
            shape: shape, window: window, configuration: configuration, primary: primary ?? theme[.accent], secondary: configuration.secondaryColor ?? theme[.selected],
            isOpaque: workspace.accessibilityDisplayShouldReduceTransparency, turns: !workspace.accessibilityDisplayShouldReduceMotion && configuration.turnsPerSecond > 0)
        switch sweep {
        case let current? where current.value == next && current.layer.holder.superlayer === surface.layer: ()
        case .some, nil:
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sweep?.layer.holder.removeFromSuperlayer()
            let layer = FocusBorderSweepLayer(next, in: surface.layer)
            surface.layer.addSublayer(layer.holder)
            sweep = (next, layer)
            CATransaction.commit()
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
        let outer = radii.expanded(by: outset)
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
            (outlineLayer.shadowPath, outlineLayer.shadowOpacity) = rimRadius > 0 ? (path, 1) : (nil, 0)
            outlineLayer.shadowColor = color
            outlineLayer.shadowOffset = .zero
            outlineLayer.shadowRadius = rimRadius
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

private struct FocusBorderSweep: Equatable {
    let shape: FocusBorderShape
    let window: CGRect
    let configuration: FocusBorderConfiguration
    let primary: PerceptualColor
    let secondary: PerceptualColor
    let isOpaque: Bool
    let turns: Bool
}

@MainActor private struct FocusBorderSweepLayer {
    let holder = CALayer()

    init(_ sweep: FocusBorderSweep, in surface: CALayer) {
        let (stretch, gradient, ring) = (CALayer(), CAGradientLayer(), CAShapeLayer())
        let configuration = sweep.configuration
        let tones = configuration.tones(from: sweep.primary.linearRGBA(.displayP3), to: sweep.secondary.linearRGBA(.displayP3))
        let phase = Double(configuration.phaseInTurns ?? 0).truncatingRemainder(dividingBy: 1)
        holder.frame = surface.bounds
        ring.frame = holder.bounds
        ring.path = sweep.shape.path
        holder.mask = ring
        stretch.position = CGPoint(x: sweep.window.midX, y: sweep.window.midY)
        gradient.colors = tones.map { tone in
            let alpha = Double(tone.color.w) * sweep.primary.alpha
            let linear = SIMD3<Double>(Double(tone.color.x), Double(tone.color.y), Double(tone.color.z)) * Double(1 + configuration.hdrBoost)
            return PerceptualColor(gamut: .displayP3, linear: linear, alpha: sweep.isOpaque && alpha > 0 ? 1 : alpha, headroom: sweep.primary.headroom).cgColor
        }
        gradient.locations = tones.map { tone in NSNumber(value: tone.location) }
        let motion: CABasicAnimation
        switch configuration.style {
        case .sheen:
            let side = max(sweep.window.width, sweep.window.height)
            let reach = side * 0.5.squareRoot()
            stretch.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            stretch.transform = CATransform3DMakeScale(sweep.window.width / side, sweep.window.height / side, 1)
            gradient.bounds = CGRect(x: 0, y: 0, width: 4 * side, height: 4 * side)
            (gradient.startPoint, gradient.endPoint) = (CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 0))
            let place = { (progress: Double) in CGPoint(x: side / 2 + reach * (2 * progress - 1), y: side / 2 - reach * (2 * progress - 1)) }
            gradient.position = place(phase)
            motion = CABasicAnimation(keyPath: #keyPath(CALayer.position))
            (motion.fromValue, motion.toValue) = (NSValue(point: place(0)), NSValue(point: place(1)))
        default:
            let side = hypot(sweep.window.width, sweep.window.height) + 2 * configuration.margin
            let turn = configuration.style == .aurora ? 2 * Double.pi : -2 * Double.pi
            stretch.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            gradient.type = .conic
            gradient.frame = stretch.bounds
            (gradient.startPoint, gradient.endPoint) = (CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 0.5))
            gradient.transform = CATransform3DMakeRotation(turn * phase, 0, 0, 1)
            motion = CABasicAnimation(keyPath: "transform.rotation.z")
            (motion.fromValue, motion.toValue) = (0, turn)
        }
        switch sweep.turns {
        case true:
            motion.duration = 1 / configuration.turnsPerSecond
            motion.timeOffset = phase * motion.duration
            motion.repeatCount = .infinity
            motion.isRemovedOnCompletion = false
            gradient.add(motion, forKey: motion.keyPath)
        case false: ()
        }
        stretch.addSublayer(gradient)
        holder.addSublayer(stretch)
    }
}

struct FocusBorderShaderView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    let configuration: FocusBorderConfiguration
    let canvas: CGSize
    let bounds: CGRect
    let cornerRadii: BezelRadii
    let tint: PerceptualColor?

    var body: some View {
        let moves = motionPolicy.permitsMotion && configuration.animationSpeed > 0 && configuration.cycleRate > 0
        let ramp = configuration.rampSamples
<<<<<<< rebuild
        let rate = CAFrameRateRange(minimum: min(15, configuration.framesPerSecond), maximum: configuration.framesPerSecond, preferred: configuration.framesPerSecond)
        ZStack {
            ForEach(configuration.strips(of: canvas, around: bounds, radii: cornerRadii).indexed(), id: \.index) { _, strip in
                picture(in: strip, rate: rate, moves: moves, ramp: ramp).frame(width: strip.width, height: strip.height).position(x: strip.midX, y: strip.midY)
            }
        }.frame(width: canvas.width, height: canvas.height).environment(\.layoutDirection, .leftToRight)
    }

    private func picture(in strip: CGRect, rate: CAFrameRateRange, moves: Bool, ramp: [SIMD4<Float>]) -> some View {
        HUDMetalCanvas(configuration: MetalSurfaceConfiguration(preferredFrameRateRange: rate), cadence: moves ? .display : .demand, accent: tint.map(AdaptiveColor.init(uniform:))) {
            _, context, budget in
            let primary = tint?.linearRGBA(.displayP3) ?? context.theme.accent
            let motion: BorderFlags = motionPolicy.permitsMotion && !budget.isPaused ? [] : .reduceMotion
            let transparency: BorderFlags = context.reduceTransparency ? .reduceTransparency : []
||||||| base
        HUDMetalCanvas(cadence: moves ? .display : .demand, accent: tint.map(AdaptiveColor.init(uniform:))) { _, context, budget in
            let primary = tint?.linearDisplayP3SIMD4 ?? context.theme.accent
            let motion: BorderFlags = motionPolicy.permitsAmbientMotion && !budget.isPaused ? [] : .reduceMotion
            let transparency: BorderFlags = context.reduceTransparency ? .reduceTransparency : []
=======
        HUDMetalCanvas(cadence: moves ? .display : .demand, accent: tint.map(AdaptiveColor.init(uniform:))) { _, context, budget in
            let primary = tint?.linearDisplayP3SIMD4 ?? context.theme.accent
            let motion: OverlayFlags = motionPolicy.permitsAmbientMotion && !budget.isPaused ? [] : .reduceMotion
            let transparency: OverlayFlags = context.reduceTransparency ? .reduceTransparency : []
>>>>>>> shaders
            let border = FocusBorderInstance(
                bounds: bounds.offsetBy(dx: -strip.minX, dy: -strip.minY).overlayBounds, cornerRadii: cornerRadii.overlayRadii, primaryColor: primary,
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
            return [
                .focusBorders(
                    FocusBorderPassInput(instances: rim + [border], time: configuration.time(at: context.frameTiming?.presentationTimestamp ?? context.time), configuration: configuration, ramp: ramp))
            ]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BezelRadii {
    fileprivate func expanded(by distance: CGFloat) -> Self {
        Self(topLeading: max(0, topLeading + distance), topTrailing: max(0, topTrailing + distance), bottomLeading: max(0, bottomLeading + distance), bottomTrailing: max(0, bottomTrailing + distance))
    }
}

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
