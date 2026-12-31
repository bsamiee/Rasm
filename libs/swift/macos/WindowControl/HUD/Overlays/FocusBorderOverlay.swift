internal import AppKit
public import Color
internal import Containers
public import CoreGraphics
public import Desktop
public import Effects
internal import EffectsLayout
internal import Encoding
internal import Interface
internal import MemberwiseInit
internal import ParametersLayout
internal import Processes
internal import QuartzCore
internal import SwiftUI
internal import Tagged
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

public enum FocusBorderStyle: String, CaseIterable, Codable, Sendable {
    case solid
    case rotatingGradient
    case aurora
    case sheen
    case ring
    case glow
    case dashed
    case breathingGlow
    case cornerBrackets
    case neonPulse
    case liquidShimmer
    case chromaticRim
    case magneticSnap

    fileprivate var stroke: (line: effect_layer_line, cyclesPerSecond: Double, rest: SIMD4<Double>, crest: SIMD4<Double>) {
        let (first, second) = (SIMD4<Double>(1, 0, 0, 0), SIMD4<Double>(0, 1, 0, 0))
        return switch self {
        case .solid: (.solid, 0, first, first)
        case .rotatingGradient: (.rotating, 1, first, second)
        case .aurora: (.aurora, 0.25, SIMD4(0.45, 0, 0, 0), SIMD4(0.45, 0, 0, 0.55))
        case .sheen: (.sheen, 0.5, first, second)
        case .ring: (.ring, 0, second, first)
        case .glow: (.glowPreset, 0, SIMD4(0.65, 0, 0.35, 0), SIMD4(0.65, 0, 0.35, 0))
        case .dashed: (.dashed, 0, first, first)
        case .breathingGlow: (.breathing, 0.5, first, SIMD4(0.35, 0, 0.65, 0))
        case .cornerBrackets: (.brackets, 0, first, first)
        case .neonPulse: (.neon, 1, SIMD4(0.9, 0, 0, 0.1), SIMD4(0, 0.75, 0, 0.25))
        case .liquidShimmer: (.shimmer, 0.4, first, second)
        case .chromaticRim: (.chromatic, 0, first, second)
        case .magneticSnap: (.snap, 1, first, second)
        }
    }
}

public enum FocusBorderAlignment: String, CaseIterable, Codable, Sendable {
    case inside
    case center
    case outside

    fileprivate var side: Float {
        switch self {
        case .inside: -1
        case .center: 0
        case .outside: 1
        }
    }
}

@MemberwiseInit(.public) public struct FocusBorderConfiguration: Codable, Equatable, Sendable {
    @MemberwiseInit(.public) public struct DashPattern: Codable, Equatable, Sendable {
        public var periodInStrokeWidths: Float = 6
        public var duty: Float = 0.6

        fileprivate var resolved: (period: Float, duty: Float) {
            let defaults = Self()
            let period = periodInStrokeWidths.isFinite && periodInStrokeWidths > 0 ? periodInStrokeWidths : defaults.periodInStrokeWidths
            return (period, duty.isFinite ? min(1, max(0, duty)) : defaults.duty)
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

    fileprivate var transition: SurfaceTransitionConfiguration { SurfaceTransitionConfiguration(openDuration: fadeDuration, closeDuration: fadeDuration, closedScale: 1, curve: .easeInOut) }

    fileprivate var frameRate: ClosedRange<Float> { min(15, framesPerSecond)...framesPerSecond }

    mutating func clamp() {
        (thickness, haloThicknessMultiplier, haloExtentMultiplier, softRimThicknessMultiplier, hdrBoost, animationSpeed, railWidth, railSpan, fadeDuration) = clampedHUDMetrics(
            thickness, haloThicknessMultiplier, haloExtentMultiplier, softRimThicknessMultiplier, hdrBoost, animationSpeed, railWidth, railSpan, fadeDuration)
        glowRadius = glowRadius.flatMap { $0.isFinite ? max(0, $0) : nil }
        sheenWidth = min(1, max(0, sheenWidth))
        railOffset = railOffset.isFinite ? railOffset : 0
        framesPerSecond = clampedHUDMetric(framesPerSecond, minimum: 1)
    }
}

struct FocusBorderDrawing: Equatable {
    let canvas: CGRect
    let frame: CGRect
    let radii: RectangleCornerRadii
    let layers: [LayerBody]
    let frameRate: ClosedRange<Float>
    let accent: PerceptualColor?

    var groups: [RegionGroup] { layers.map { layer in RegionGroup(effect_layer_region(frame, radii: radii), layer: layer) } }
}

@MainActor final class FocusBorderOverlayController {
    private struct Surface {
        let host: OverlaySurface
        let line: RegionLineLayer
        let display: Display.ID
    }

    private let logger = Logger(subsystem: "WindowControl", category: "FocusBorder")
    private var configuration: FocusBorderConfiguration
    private let appearance: OverlayAppearance
    private let capabilities: Set<OverlayCapability>
    private let makePanels: (SurfaceTransitionConfiguration) -> OverlayPanels<FocusBorderSurface>
    private var panels: OverlayPanels<FocusBorderSurface>?
    private var surface: Surface?
    private var ordered: (window: CGWindowID, stackingOrder: Int?, level: Int32?, panels: [Int], ignoresScreenCapture: Bool)?
    private var target: (window: WindowSnapshot, connection: ServerConnection?, accent: PerceptualColor?)?
    private var panelCanvas: CGRect?
    private lazy var movement = FramePacer { [weak self] _ in self?.follow() }
    private var appearanceObservers: [NotificationCenter.ObservationToken] = []

    init(
        configuration: FocusBorderConfiguration = FocusBorderConfiguration(), appearance: OverlayAppearance = .standard, capabilities: Set<OverlayCapability> = OverlaySurface.capabilities,
        host: PanelHost = .live
    ) {
        self.configuration = configuration
        self.configuration.clamp()
        self.appearance = appearance
        self.capabilities = capabilities
        makePanels = { transition in OverlayPanels { SurfacePanel(profile: .hudOverlay(), transitionConfiguration: transition, host: host) } }
        let workspace = NSWorkspace.shared
        appearanceObservers = [
            workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSColor.self, for: .systemColorsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { [weak self] _ in self?.refreshAppearance() }
        ]
    }

    // --- [PRESENTATION]

    func configure(_ configuration: FocusBorderConfiguration) throws(WindowServerError) {
        let previous = self.configuration
        self.configuration = configuration
        self.configuration.clamp()
        surface = self.configuration.ignoresScreenCapture == previous.ignoresScreenCapture ? surface : nil
        (self.configuration.fadeDuration == previous.fadeDuration ? nil : panels.take())?.dismiss(animated: false)
        try redraw()
    }

    private func redraw() throws(WindowServerError) {
        switch target {
        case let current?: try show(current.window, on: current.connection, accent: current.accent)
        case nil: ()
        }
    }

    func show(_ window: WindowSnapshot, on connection: ServerConnection?, accent: PerceptualColor? = nil) throws(WindowServerError) {
        let previous = target?.window
        (previous?.matches(window) == true && target?.connection === connection ? nil : movement)?.stop()
        panelCanvas = nil
        target = (window, connection, accent)
        let environment = environment(accent: accent)
        let configuration = configuration.colored(accent: accent, in: environment)
        switch configuration.drawing(around: window, appearance: appearance, accent: accent, scale: environment.displayScale) {
        case let drawing?:
            let level = try connection.map { connection throws(WindowServerError) in try WindowServerSession.confirm(window, in: connection.window(id: window.id.rawValue, reading: [])).level }
            surface = layered(drawing, around: window, level: level, in: environment, on: connection)
            switch surface {
            case .some:
                ordered = nil
                panels?.dismiss(animated: false)
            case nil: try present(drawing, around: window, level: level, on: connection)
            }
            switch window.displayID.screen {
            case let screen? where movement.isAttached && previous?.displayID != window.displayID: movement.attach(to: screen)
            case .some, nil: ()
            }
        case nil:
            movement.stop()
            (surface, ordered) = (nil, nil)
            panels?.dismiss(animated: false)
        }
    }

    func hide(animated: Bool = true) {
        movement.stop()
        (target, ordered, panelCanvas) = (nil, nil, nil)
        surface.take().flatMap { shown in animated ? shown.host : nil }?.fade(to: 0, lasting: configuration.fadeDuration)
        panels?.dismiss(animated: animated)
    }

    private func environment(accent: PerceptualColor?) -> EnvironmentValues {
        let scales = target.map { target in NSScreen.screens.filter { screen in screen.frame.applying(.quartzToAppKit).intersects(target.window.frame) }.map(\.backingScaleFactor) }
        var environment = EnvironmentValues()
        environment.themeAccent = accent.map(AdaptiveColor.init(uniform:))
        environment.colorScheme = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        environment.displayScale = scales?.max() ?? 1
        return environment
    }

    private func refreshAppearance() {
        do throws(WindowServerError) { try redraw() } catch {
            hide()
            logger.debug("Focus border appearance refresh skipped: \(String(describing: error), privacy: .public)")
        }
    }

    // --- [MOVEMENT]

    @discardableResult func follows(_ window: WindowSnapshot) -> Bool {
        switch target {
        case let current? where current.window.matches(window) && current.connection != nil && (surface != nil || ordered != nil):
            switch current.window.displayID.screen ?? NSScreen.main {
            case let screen? where !movement.isAttached: movement.attach(to: screen)
            case .some, nil: ()
            }
            return movement.isAttached
        default: return false
        }
    }

    private func follow() {
        do throws(WindowServerError) {
            switch (target?.window, target?.connection) {
            case (let window?, let connection?):
                let frame = try connection.placements(of: [window.id.rawValue])[window.id.rawValue]
                switch frame {
                case window.frame?: movement.stop()
                case let frame? where frame.isFiniteNonEmpty:
                    _ = try WindowServerSession.confirm(window, in: connection.window(id: window.id.rawValue, reading: []))
                    try place(frame, alongside: [], on: connection)
                default: hide(animated: false)
                }
            default: movement.stop()
            }
        } catch .noSuchProcess, .absent {
            hide(animated: false)
        } catch {
            movement.stop()
            logger.debug("Focus border movement unavailable: \(String(describing: error), privacy: .public)")
        }
    }

    func place(_ frame: CGRect, alongside operations: [WindowTransactionOperation], on connection: ServerConnection) throws(WindowServerError) {
        switch target {
        case let current? where current.connection === connection && current.window.frame != frame && (surface != nil || ordered != nil):
            let window = current.window
            let previous = window.frame
            let display = window.displayID.bounds.contains(frame) ? window.displayID : Display.screens().display(holding: frame, preferring: window.displayID)?.id ?? window.displayID
            let translates = display == window.displayID && previous.size == frame.size
            let canvas = (surface?.host.frame ?? panelCanvas)?.offsetBy(dx: frame.minX - previous.minX, dy: frame.minY - previous.minY)
            switch (surface, canvas) {
            case (let surface?, let canvas?) where translates:
                try surface.host.updateFrame(canvas, alongside: operations)
                target?.window.frame = frame
            case (nil, let canvas?) where translates && display.bounds.contains(canvas) && capabilities.contains(.windowMove):
                let moves = (ordered?.panels ?? []).map { number in WindowTransactionOperation.move(CGWindowID(number), to: canvas.origin) }
                try connection.performTransaction(operations + moves)
                panelCanvas = canvas
                target?.window.frame = frame
            default:
                try connection.performTransaction(operations)
                try show(window.with { ($0.frame, $0.displayID) = (frame, display) }, on: connection, accent: current.accent)
            }
        default: try connection.performTransaction(operations)
        }
    }

    // --- [PANELS]

    private func present(_ drawing: FocusBorderDrawing, around window: WindowSnapshot, level: Int32?, on connection: ServerConnection?) throws(WindowServerError) {
        let panels = self.panels ?? makePanels(configuration.transition)
        self.panels = panels
        let displays = Display.screens()
        let split = displays.map { display in (display, drawing.canvas.intersection(display.bounds)) }.filter { _, part in part.isFiniteNonEmpty }
        let parts = split.isEmpty ? displays.filter { display in display.id == window.displayID }.map { display in (display, drawing.canvas) } : split
        let shown = panels.show(parts, as: .hudOverlay(level: level.map { level in NSWindow.Level(rawValue: Int(level)) } ?? .floating)) { part in FocusBorderSurface(drawing: drawing, part: part) }
        let numbers = shown.compactMap { panel in panel.panelWindow.flatMap { window in window.windowNumber > 0 ? window.windowNumber : nil } }
        panelCanvas = parts.count == 1 && parts.first?.1 == drawing.canvas && numbers.count == 1 ? drawing.canvas : nil
        let next = (window: window.id.rawValue, stackingOrder: Int?.some(window.stackingOrder), level: level, panels: numbers, ignoresScreenCapture: configuration.ignoresScreenCapture)
        let isOrdered = ordered.map { ordered in ordered == next } == true || window.id.rawValue == kCGNullWindowID
        (isOrdered ? [] : shown).forEach { panel in panel.order(.above, relativeTo: Int(window.id.rawValue)) }
        try (isOrdered ? [] : numbers).forEach { panel throws(WindowServerError) in try connection?.setWindowCaptureIgnored(configuration.ignoresScreenCapture, for: CGWindowID(panel)) }
        ordered = isOrdered ? ordered : next
    }

    // --- [LAYER]

    private func layered(_ drawing: FocusBorderDrawing, around window: WindowSnapshot, level: Int32?, in environment: EnvironmentValues, on connection: ServerConnection?) -> Surface? {
        let isLayer = configuration.prefersLayer && capabilities.contains(.layerContext) && drawing.layers.allSatisfy { layer in layer.surface == nil && layer.foil == nil && layer.flakes == nil }
        let line =
            isLayer
            ? RegionLineLayer.Drawing(
                drawing.layers.flatMap(\.styles), in: drawing.canvas.size, along: UnevenRoundedRectangle(cornerRadii: drawing.radii), over: drawing.frame,
                context: EffectContext(environment: environment, colors: drawing.layers.flatMap(\.authoredColors)),
                frameRate: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : drawing.frameRate) : nil
        let drawn = line.map { line in
            Result { () throws(WindowServerError) in
                let held = surface.flatMap { shown in shown.display == window.displayID ? shown : nil }
                let shown =
                    switch held {
                    case let held?: held
                    case nil: try claimed(covering: drawing.canvas, on: window.displayID, scale: environment.displayScale, connection: connection)
                    }
                try shown.host.updateFrame(drawing.canvas, backingScale: environment.displayScale)
                shown.line.layer.frame = shown.host.layer.bounds
                shown.line.show(line)
                let raised: [WindowTransactionOperation] = level.map { level in [.level(shown.host.windowID, level)] } ?? []
                try shown.host.commit(raised + [.order(shown.host.windowID, relativeTo: window.id.rawValue, placement: .above)])
                (held == nil ? shown.host : nil)?.fade(to: 1, lasting: configuration.fadeDuration, from: 0)
                return shown
            }
        }
        switch drawn {
        case .success(let shown)?: return shown
        case .failure(let error)?:
            logger.debug("Focus border surface unavailable: \(String(describing: error), privacy: .public)")
            return nil
        case nil: return nil
        }
    }

    private func claimed(covering canvas: CGRect, on display: Display.ID, scale: CGFloat, connection: ServerConnection?) throws(WindowServerError) -> Surface {
        let host = try OverlaySurface(frame: canvas, connectionID: connection?.sharedConnectionID, backingScale: scale, ignoreForScreenCapture: configuration.ignoresScreenCapture)
        let line = RegionLineLayer()
        host.layer.addSublayer(line.layer)
        return Surface(host: host, line: line, display: display)
    }
}

struct FocusBorderSurface: View {
    let drawing: FocusBorderDrawing
    let part: CGRect

    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.themeAccent) private var inheritedAccent

    var body: some View {
        let (shift, rate) = (CGSize(width: drawing.canvas.minX - part.minX, height: drawing.canvas.minY - part.minY), drawing.frameRate)
        let groups = drawing.groups.map { group in
            group.with { group in
                group.frame = group.frame.offsetBy(dx: shift.width, dy: shift.height)
                group.layer = motionPolicy.permitsMotion ? group.layer : group.layer.still
            }
        }
        let range = CAFrameRateRange(minimum: rate.lowerBound, maximum: rate.upperBound, preferred: rate.upperBound)
        RegionSurface(groups, configuration: MetalSurfaceConfiguration(preferredFrameRateRange: range, presentsWithTransaction: true)).environment(\.layoutDirection, .leftToRight).environment(
            \.themeAccent, drawing.accent.map(AdaptiveColor.init(uniform:)) ?? inheritedAccent)
    }
}

// --- [APPEARANCE]

extension FocusBorderConfiguration {
    public func defaultLayers(of window: WindowSnapshot) -> [LayerBody] { thickness > 0 ? [LayerBody(surface: nil, styles: strokes + rails(around: window))] : [] }

    private var strokes: [LayerStyle] {
        let drawn = style.stroke
        let primary = primaryColor ?? PerceptualColor(cgColor: NSColor.controlAccentColor.cgColor) ?? PerceptualColor(gamut: .displayP3, linear: SIMD3(0, 0.2, 1))
        let palette = [primary, secondaryColor ?? primary, glowColor ?? primary, PerceptualColor(gamut: .displayP3, linear: SIMD3(1, 1, 1))]
        let mixed = { (shares: SIMD4<Double>) in
            let parts: [SIMD3<Double>] = zip(palette, [shares.x, shares.y, shares.z, shares.w]).map { color, share in color.linear(.displayP3) * share }
            let light: SIMD3<Double> = parts.reduce(.zero) { sum, part in sum + part }
            return PerceptualColor(gamut: .displayP3, linear: light, alpha: primary.alpha, headroom: primary.headroom)
        }
        let halo: CGFloat =
            switch (glowRadius, drawn.line.glow.z > 0) {
            case (let radius?, _): max(0, radius)
            case (nil, true): thickness * haloThicknessMultiplier
            case (nil, false): 0
            }
        let thrown = max(halo, softRim ? thickness * softRimThicknessMultiplier : 0)
        var line = drawn.line
        let dash = style == .dashed ? (dashPattern ?? DashPattern()).resolved : (line.wave.period, line.wave.pulse.hold)
        let sheen = style == .sheen ? (sheenWidth / 2, sheenWidth / 2) : (line.wave.pulse.rise, line.wave.pulse.fall)
        (line.wave.period, line.wave.pulse.hold, line.wave.pulse.rise, line.wave.pulse.fall) = (dash.0, dash.1, sheen.0, sheen.1)
        let phase = phaseInTurns.flatMap { turns in turns.isFinite ? turns : nil } ?? 0
        line.phase = phase - phase.rounded(.down)
        line.light *= 1 + hdrBoost
        line.standing = colorRamp != nil && drawn.rest == drawn.crest ? 1 : 0
        let rate = clampedHUDMetric(cyclesPerSecond.map(Double.init) ?? drawn.cyclesPerSecond) * Double(animationSpeed)
        let mixture = ColorGradient(colors: drawn.rest == drawn.crest ? [mixed(drawn.rest)] : [mixed(drawn.rest), mixed(drawn.crest)], interpolation: .linear)
        let colors = colorRamp.flatMap { ramp in ramp.stops.isEmpty ? nil : ramp } ?? mixture
        let stroke = { (line: effect_layer_line, colors: ColorGradient) in LayerStyle.stroke(RegionLine(line, thickness: thickness, side: alignment.side, colors: colors, cyclesPerSecond: rate)) }
        let shed = { (line: effect_layer_line, radius: CGFloat) -> effect_layer_line in
            line.with { line in line.glow = radius > 0 ? packed_float3(x: Float(radius / thickness), y: Float(haloExtentMultiplier), z: 1) : packed_float3() }
        }
        let glow: LayerStyle? = halo > 0 ? glowColor.map { color in stroke(shed(line, halo), ColorGradient(colors: [color])) } : nil
        let own = stroke(shed(line, glow == nil ? thrown : 0), colors)
        return [glow, own].compactMap(\.self)
    }

    private func rails(around window: WindowSnapshot) -> [LayerStyle] {
        let start = Double(min(max(railOffset, 0), 1))
        let isGrouped = tabbedRail && window.tabGroupID != nil && railSpan == 0
        let end: Double = isGrouped ? 1 : min(max(Double(railOffset + railSpan), start), 1)
        let outline = OverlayOutline(size: window.frame.size, radii: cornerRadii ?? window.cornerRadii)
        let isShown: Bool = end > start && railWidth > 0
        let top: (SwiftUI.Edge, Double)? = isShown && tabbedRail ? (.top, Double(window.frame.width)) : nil
        let leading: (SwiftUI.Edge, Double)? = isShown && stackedRail && !isGrouped ? (.leading, Double(window.frame.height)) : nil
        let color = (secondaryColor ?? primaryColor).map { color in Color(cgColor: color.cgColor) } ?? .accentColor
        return [top, leading].compactMap(\.self).map { edge, length -> LayerStyle in
            var line = effect_layer_line.solid
            (line.part, line.place) = (outline.part(of: edge, over: (start * length)...(end * length)), alignment.side * Float(thickness) / 2)
            line.light *= 1 + hdrBoost
            return .stroke(RegionLine(line, thickness: CGFloat(railWidth), side: -1), color: .stated(color))
        }
    }

    fileprivate func colored(accent: PerceptualColor?, in environment: EnvironmentValues) -> Self {
        let theme = environment.theme.colors.resolved(in: environment)
        var colored = self
        colored.primaryColor = primaryColor ?? accent ?? PerceptualColor(cgColor: NSColor.controlAccentColor.cgColor) ?? theme[.accent]
        colored.secondaryColor = secondaryColor ?? theme[.selected]
        colored.softRim = softRim && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        return colored
    }

    func drawing(around window: WindowSnapshot, appearance: OverlayAppearance = .standard, accent: PerceptualColor? = nil, scale: CGFloat = 1) -> FocusBorderDrawing? {
        let layers = window.frame.isFiniteNonEmpty ? appearance.border(window, self) : []
        let radii = (cornerRadii ?? window.cornerRadii).rectangle
        let whole = effect_layer_region(CGRect(origin: .zero, size: window.frame.size), radii: radii)
        let thrown: CGFloat = layers.map { layer in RegionGroup(whole, layer: layer).spread() }.max() ?? 0
        let margin: CGFloat = thrown + 2 / scale
        let canvas = window.frame.insetBy(dx: -margin, dy: -margin).pixelAligned(scale: scale)
        let frame = window.frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
        return layers.isEmpty || !canvas.isFiniteNonEmpty ? nil : FocusBorderDrawing(canvas: canvas, frame: frame, radii: radii, layers: layers, frameRate: frameRate, accent: accent)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlaySurface {
    fileprivate func fade(to opacity: Float, lasting duration: CFTimeInterval, from initial: Float? = nil) {
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? min(duration, Motion().reducedDuration) : duration
        let key = #keyPath(CALayer.opacity)
        let start = initial ?? layer.presentation()?.opacity ?? layer.opacity
        CATransaction.withoutActions {
            layer.opacity = opacity
            switch duration {
            case let duration where duration > 0 && start != opacity:
                let animation = CABasicAnimation(keyPath: key)
                (animation.fromValue, animation.toValue, animation.duration, animation.timingFunction) = (start, opacity, duration, CAMediaTimingFunction(name: .easeInEaseOut))
                CATransaction.setCompletionBlock(opacity == 0 ? { withExtendedLifetime(self) {} } : nil)
                layer.add(animation, forKey: key)
            default: layer.removeAnimation(forKey: key)
            }
        }
    }
}
