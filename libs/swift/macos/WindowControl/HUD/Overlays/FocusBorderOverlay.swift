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

@DefaultedCodable @MemberwiseInit(.public) public struct FocusBorderConfiguration: Equatable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct DashPattern: Equatable, Sendable {
        public var periodInStrokeWidths: Float = 6
        public var duty: Float = 0.6

        fileprivate var resolved: (period: Float, duty: Float) {
            let defaults = Self()
            let period = periodInStrokeWidths.isFinite && periodInStrokeWidths > 0 ? periodInStrokeWidths : defaults.periodInStrokeWidths
            return (period, duty.clamped(to: 0...1, fallback: defaults.duty))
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
    @Init(.public) private var framesPerSecond: Float = 30
    @Init(.public) private var minimumFramesPerSecond: Float = 15
    public var phaseInTurns: Float? = nil
    public var colorRamp: ColorGradient? = nil
    public var dashPattern: DashPattern? = nil
    public var haloThicknessMultiplier: CGFloat = 3
    public var haloExtentMultiplier: CGFloat = 3
    public var softRimThicknessMultiplier: CGFloat = 0.5
    public var softRim = false

    @Init(.public) private var tabbedRail = false
    @Init(.public) private var stackedRail = false
    @Init(.public) private var railWidth: Float = 3
    @Init(.public) private var railOffset: Float = 0
    @Init(.public) private var railSpan: Float = 0

    public var fadeDuration: CFTimeInterval = 0.14
    public var prefersLayer = true
    public var ignoresScreenCapture = true

    public var frameRate: ClosedRange<Float> {
        get {
            let (minimum, maximum) = normalizedRates
            return min(minimum, maximum)...maximum
        }
        set { (minimumFramesPerSecond, framesPerSecond) = (newValue.lowerBound, newValue.upperBound) }
    }

    public var rails: (tabbed: Bool, stacked: Bool, width: Float, offset: Float, span: Float) {
        get { (tabbedRail, stackedRail, railWidth, railOffset, railSpan) }
        set { (tabbedRail, stackedRail, railWidth, railOffset, railSpan) = newValue }
    }

    fileprivate var transition: SurfaceTransitionConfiguration { SurfaceTransitionConfiguration(openDuration: fadeDuration, closeDuration: fadeDuration, closedScale: 1, curve: .easeInOut) }

    private var normalizedRates: (minimum: Float, maximum: Float) {
        let limits = Float(1) ... .greatestFiniteMagnitude
        return (minimumFramesPerSecond.clamped(to: limits, fallback: Self().minimumFramesPerSecond), framesPerSecond.clamped(to: limits, fallback: Self().framesPerSecond))
    }

    mutating func clamp() {
        (thickness, haloThicknessMultiplier, haloExtentMultiplier, softRimThicknessMultiplier, hdrBoost, animationSpeed, railWidth, railSpan, fadeDuration) = clampedHUDMetrics(
            thickness, haloThicknessMultiplier, haloExtentMultiplier, softRimThicknessMultiplier, hdrBoost, animationSpeed, railWidth, railSpan, fadeDuration)
        (minimumFramesPerSecond, framesPerSecond) = normalizedRates
        glowRadius = glowRadius.finiteLength
        sheenWidth = sheenWidth.clamped(to: 0...1, fallback: Self().sheenWidth)
        railOffset = railOffset.isFinite ? railOffset : 0
    }
}

extension FocusBorderConfiguration {
    private var strokes: [LayerStyle] {
        let drawn = style.stroke
        let primary = primaryColor ?? EnvironmentValues().resolvedPalette[.accent]
        let palette = [primary, secondaryColor ?? primary, glowColor ?? primary]
        let mixed = { (shares: SIMD4<Double>) in
            let parts = zip(palette, [shares.x, shares.y, shares.z]).filter { _, share in share > 0 }
            let light = parts.reduce(SIMD3<Double>(repeating: shares.w)) { sum, part in sum + part.0.linear(.displayP3) * part.1 }
            let alpha = parts.reduce(shares.w * primary.alpha) { sum, part in sum + part.0.alpha * part.1 }
            return PerceptualColor(gamut: .displayP3, linear: light, alpha: alpha, headroom: parts.compactMap { color, _ in color.headroom }.max())
        }
        let halo = glowRadius.finiteLength ?? (drawn.line.glow.z > 0 ? thickness * haloThicknessMultiplier : 0)
        let rim = softRim ? thickness * softRimThicknessMultiplier : 0
        var line = drawn.line
        let dash = style == .dashed ? (dashPattern ?? DashPattern()).resolved : (line.wave.period, line.wave.pulse.hold)
        let sheen = style == .sheen ? (sheenWidth / 2, sheenWidth / 2) : (line.wave.pulse.rise, line.wave.pulse.fall)
        (line.wave.period, line.wave.pulse.hold, line.wave.pulse.rise, line.wave.pulse.fall) = (dash.0, dash.1, sheen.0, sheen.1)
        let phase = phaseInTurns.flatMap { turns in turns.isFinite ? turns : nil } ?? 0
        line.phase = phase - phase.rounded(.down)
        line.light *= 1 + hdrBoost
        line.standing = colorRamp != nil && drawn.rest == drawn.crest ? 1 : 0
        let rate = (cyclesPerSecond.map(Double.init) ?? drawn.cyclesPerSecond).clamped(fallback: drawn.cyclesPerSecond) * Double(animationSpeed)
        let colors =
            colorRamp.flatMap { ramp in ramp.stops.isEmpty ? nil : ramp }
            ?? ColorGradient(colors: drawn.rest == drawn.crest ? [mixed(drawn.rest)] : [mixed(drawn.rest), mixed(drawn.crest)], interpolation: .linear)
        func stroke(_ colors: ColorGradient, halo radius: CGFloat) -> LayerStyle {
            let profile = line.with { line in line.glow = radius > 0 ? packed_float3(x: Float(radius / thickness), y: Float(haloExtentMultiplier), z: 1) : packed_float3() }
            return .stroke(RegionLine(profile, thickness: thickness, side: alignment.side, colors: colors, cyclesPerSecond: rate))
        }
        let glow = halo > 0 ? glowColor.map { color in stroke(ColorGradient(colors: [color]), halo: halo) } : nil
        let own = stroke(colors, halo: glow == nil ? max(halo, rim) : rim)
        return [glow, own].compactMap(\.self)
    }

    public func defaultLayers(of window: WindowSnapshot) -> [LayerBody] { thickness > 0 ? [LayerBody(surface: nil, styles: strokes + railStyles(around: window))] : [] }

    func drawing(around window: WindowSnapshot, appearance: OverlayAppearance = .standard, accent: PerceptualColor? = nil, scale: CGFloat = 1, refreshInterval: Duration? = nil) -> FocusBorderDrawing?
    {
        let layers = window.frame.isFiniteNonEmpty ? appearance.border(window, self) : []
        let radii = (cornerRadii ?? window.cornerRadii).rectangle
        let whole = effect_layer_region(CGRect(origin: .zero, size: window.frame.size), radii: radii)
        let context = EffectContext.idle.with { $0.pixelLength = 1 / scale }
        let thrown = layers.lazy.map { layer in RegionGroup(whole, layer: layer).spread(in: context) }.max() ?? 0
        let margin = thrown + appearance.overscan(pixelLength: 1 / scale)
        let canvas = window.frame.insetBy(dx: -margin, dy: -margin).pixelAligned(scale: scale)
        let frame = window.frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
        let ceiling = refreshInterval.flatMap { $0 > .zero ? max(1, Float(Duration.seconds(1) / $0)) : nil }
        let rate = ceiling.map { frameRate.clamped(to: 1...$0) } ?? frameRate
        return layers.isEmpty || !canvas.isFiniteNonEmpty ? nil : FocusBorderDrawing(canvas: canvas, frame: frame, radii: radii, layers: layers, frameRate: rate, accent: accent, scale: scale)
    }

    fileprivate func colored(accent: PerceptualColor?, in environment: EnvironmentValues) -> Self {
        let theme = environment.resolvedPalette
        var colored = self
        colored.primaryColor = primaryColor ?? accent ?? theme[.accent]
        colored.secondaryColor = secondaryColor ?? theme[.selected]
        colored.softRim = softRim && !environment.accessibilityReduceTransparency
        return colored
    }

    private func railStyles(around window: WindowSnapshot) -> [LayerStyle] {
        let rail = rails
        let start = Double(rail.offset.clamped(to: 0...1, fallback: 0))
        let isGrouped = rail.tabbed && window.tabGroupID != nil && rail.span == 0
        let end: Double = isGrouped ? 1 : min(Double(rail.offset + rail.span), 1)
        let outline = OverlayOutline(size: window.frame.size, radii: cornerRadii ?? window.cornerRadii)
        let isShown = end > start && rail.width > 0
        let top: (SwiftUI.Edge, Double)? = isShown && rail.tabbed ? (.top, Double(window.frame.width)) : nil
        let leading: (SwiftUI.Edge, Double)? = isShown && rail.stacked && !isGrouped ? (.leading, Double(window.frame.height)) : nil
        let color = (secondaryColor ?? primaryColor).map { EffectColor($0) } ?? .theme(.accent)
        return [top, leading].compactMap(\.self).map { edge, length -> LayerStyle in
            var line = effect_layer_line.solid
            (line.part, line.place) = (outline.part(of: edge, over: (start * length)...(end * length)), alignment.side * Float(thickness) / 2)
            line.light *= 1 + hdrBoost
            return .stroke(RegionLine(line, thickness: CGFloat(rail.width), side: -1), color: color)
        }
    }
}

@MainActor final class FocusBorderOverlayController {
    @MainActor private struct Surface {
        let host: OverlaySurface
        let line = RegionLineLayer()

        init(_ drawing: FocusBorderDrawing, connection: ServerConnection, ignoringCapture: Bool) throws(WindowServerError) {
            host = try OverlaySurface(frame: drawing.canvas, connectionID: connection.sharedConnectionID, backingScale: drawing.scale, ignoreForScreenCapture: ignoringCapture)
            host.layer.addSublayer(line.layer)
        }
    }

    private let logger = Logger(subsystem: "WindowControl", category: "FocusBorder")
    private var configuration: FocusBorderConfiguration
    private let appearance: OverlayAppearance
    private let capabilities: Set<OverlayCapability>
    private let makePanels: (SurfaceTransitionConfiguration) -> OverlayPanels<FocusBorderSurface>
    private var panels: OverlayPanels<FocusBorderSurface>?
    private var surface: Surface?
    private var ordered: (window: CGWindowID, stackingOrder: Int, level: Int32, panels: [Int], ignoresScreenCapture: Bool)?
    private let lost: @MainActor () -> Void
    private var target: (window: WindowSnapshot, connection: ServerConnection, displays: [Display], accent: PerceptualColor?)?
    private var panelCanvas: CGRect?
    private lazy var movement = FramePacer { [weak self] _ in self?.follow() }
    private var appearanceObservers: [NotificationCenter.ObservationToken] = []

    init(
        configuration: FocusBorderConfiguration = FocusBorderConfiguration(), appearance: OverlayAppearance = .standard, capabilities: Set<OverlayCapability> = OverlaySurface.capabilities,
        host: PanelHost = .live, lost: @escaping @MainActor () -> Void = {}
    ) {
        self.lost = lost
        self.configuration = configuration
        self.configuration.clamp()
        self.appearance = appearance
        self.capabilities = capabilities
        makePanels = { transition in OverlayPanels { SurfacePanel(profile: .hudOverlay(), theme: appearance.theme ?? .system, transitionConfiguration: transition, host: host) } }
        let workspace = NSWorkspace.shared
        appearanceObservers = [
            workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSColor.self, for: .systemColorsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { [weak self] _ in self?.refreshAppearance() }
        ]
    }

    // --- [PRESENTATION]

    func configure(_ configuration: FocusBorderConfiguration) throws(WindowServerError) {
        let previous = exchange(&self.configuration, with: configuration)
        self.configuration.clamp()
        surface = configuration.ignoresScreenCapture == previous.ignoresScreenCapture ? surface : nil
        (configuration.fadeDuration == previous.fadeDuration ? nil : panels.take())?.dismiss(animated: false)
        do throws(WindowServerError) { try redraw() } catch {
            self.configuration = previous
            invalidate()
            throw error
        }
    }

    func show(_ window: WindowSnapshot, on connection: ServerConnection, displays: [Display], accent: PerceptualColor? = nil) throws(WindowServerError) {
        let attached = displays.filter(\.canPresent)
        let display = attached[id: window.displayID]
        let continues =
            target.map { previous in
                previous.connection === connection && previous.window.matches(window) && previous.displays[id: previous.window.displayID] == display
                    && display?.configuration.isCurrentAttachment == true
            } == true
        surface = continues ? surface : nil
        (continues ? nil : movement)?.stop()
        panelCanvas = nil
        target = (window, connection, attached, accent)
        let scales = attached.lazy.filter { $0.bounds.intersects(window.frame) }.map(\.drawingScale)
        var environment = appearance.environment(scale: scales.max() ?? 1)
        environment.themeAccent = accent.map(AdaptiveColor.init(uniform:))
        environment.renderActivity = environment.renderActivityPolicy.activity(under: PowerMonitor.shared.load())
        let configuration = configuration.colored(accent: accent, in: environment)
        let drawing = configuration.drawing(around: window, appearance: appearance, accent: accent, scale: environment.displayScale, refreshInterval: display?.refreshInterval)
        switch (display, drawing) {
        case (nil, _): invalidate()
        case (let display?, let drawing?):
            let level = try WindowServerSession.confirm(window, in: connection.window(id: window.id.rawValue, reading: [])).level
            try WindowServerError.require(!display.isRetired, .cancelled)
            surface = layered(drawing, around: window, level: level, in: environment, on: connection)
            switch surface {
            case .some:
                ordered = nil
                panels?.dismiss(animated: false)
            case nil: try present(drawing, around: window, level: level, on: connection, displays: attached)
            }
        case (.some, nil):
            movement.stop()
            (surface, ordered) = (nil, nil)
            panels?.dismiss(animated: false)
        }
    }

    func hide(animated: Bool = true) {
        movement.stop()
        (target, ordered, panelCanvas) = (nil, nil, nil)
        surface.take().flatMap { shown in animated ? shown.host : nil }?.fade(to: 0, lasting: fadeDuration)
        panels?.dismiss(animated: animated)
    }

    private func redraw() throws(WindowServerError) {
        switch target {
        case let current? where current.displays[id: current.window.displayID]?.configuration.isCurrentAttachment == true:
            try show(current.window, on: current.connection, displays: current.displays, accent: current.accent)
        case .some: invalidate()
        case nil: ()
        }
    }

    private var fadeDuration: CFTimeInterval {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? min(configuration.fadeDuration, (appearance.theme ?? .system).motion.reducedDuration) : configuration.fadeDuration
    }

    private func invalidate() {
        hide(animated: false)
        lost()
    }

    private func refreshAppearance() {
        do throws(WindowServerError) { try redraw() } catch {
            invalidate()
            logger.debug("Focus border appearance refresh skipped: \(String(describing: error), privacy: .public)")
        }
    }

    // --- [MOVEMENT]

    @discardableResult func follows(_ window: WindowSnapshot) -> Bool {
        let display = target.flatMap { current in current.window.matches(window) && (surface != nil || ordered != nil) ? current.displays[id: current.window.displayID] : nil }
        let current = display?.configuration.isCurrentAttachment == true
        switch current && !movement.isAttached ? display?.id.screen : nil {
        case let screen?: movement.attach(to: screen)
        case nil where !current: movement.stop()
        case nil: ()
        }
        return movement.isAttached
    }

    func place(_ frame: CGRect, alongside operations: [WindowTransactionOperation], on connection: ServerConnection) throws(WindowServerError) {
        switch target {
        case let current? where current.connection === connection && current.window.frame != frame && (surface != nil || ordered != nil):
            let window = current.window
            let previous = window.frame
            let source = current.displays[id: window.displayID]
            let canvas = (surface?.host.frame ?? panelCanvas)?.offsetBy(dx: frame.minX - previous.minX, dy: frame.minY - previous.minY)
            let translates = source?.configuration.isCurrentAttachment == true && previous.size == frame.size && canvas.map { frame in source?.bounds.contains(frame) == true } == true
            switch (surface, canvas) {
            case (let surface?, let canvas?) where translates:
                try surface.host.updateFrame(canvas, alongside: operations)
                target?.window.frame = frame
            case (nil, let canvas?) where translates && capabilities.contains(.windowMove):
                let moves = (ordered?.panels ?? []).map { number in WindowTransactionOperation.move(CGWindowID(number), to: canvas.origin) }
                try connection.performTransaction(operations + moves)
                panelCanvas = canvas
                target?.window.frame = frame
            default:
                try connection.performTransaction(operations)
                let display = current.displays.display(holding: frame, preferring: window.displayID)
                switch display {
                case let display? where source?.configuration.isCurrentAttachment == true && display.configuration.isCurrentAttachment:
                    try show(window.with { ($0.frame, $0.displayID) = (frame, display.id) }, on: connection, displays: current.displays, accent: current.accent)
                case .some, nil: invalidate()
                }
            }
        default: try connection.performTransaction(operations)
        }
    }

    private func follow() {
        do throws(WindowServerError) {
            switch target {
            case let current? where current.displays[id: current.window.displayID]?.configuration.isCurrentAttachment == false: invalidate()
            case let current?:
                let window = current.window
                let connection = current.connection
                let record = try WindowServerSession.confirm(window, in: connection.window(id: window.id.rawValue, reading: []))
                switch record.bounds {
                case window.frame: movement.stop()
                case let frame where frame.isFiniteNonEmpty: try place(frame, alongside: [], on: connection)
                default: invalidate()
                }
            case nil: movement.stop()
            }
        } catch {
            invalidate()
            logger.debug("Focus border movement unavailable: \(String(describing: error), privacy: .public)")
        }
    }

    // --- [PANELS]

    private func present(_ drawing: FocusBorderDrawing, around window: WindowSnapshot, level: Int32, on connection: ServerConnection, displays: [Display]) throws(WindowServerError) {
        let panels = self.panels ?? makePanels(configuration.transition)
        self.panels = panels
        let parts = displays.compactMap { display -> (Display, CGRect)? in
            let margin = appearance.overscan(pixelLength: max(0, 1 / display.drawingScale - 1 / drawing.scale))
            let frame = drawing.canvas.insetBy(dx: -margin, dy: -margin).intersection(display.bounds)
            return frame.isFiniteNonEmpty ? (display, frame) : nil
        }
        let shown = panels.show(parts, as: .hudOverlay(level: NSWindow.Level(rawValue: Int(level)))) { part in FocusBorderSurface(drawing: drawing, part: part) }
        let numbers = shown.compactMap { panel in panel.panelWindow.flatMap { window in window.windowNumber > 0 ? window.windowNumber : nil } }
        panelCanvas = parts.count == 1 && parts.first?.1 == drawing.canvas && numbers.count == 1 ? parts.first?.0.placement(of: drawing.canvas)?.quartz : nil
        let next = (window: window.id.rawValue, stackingOrder: window.stackingOrder, level: level, panels: numbers, ignoresScreenCapture: configuration.ignoresScreenCapture)
        switch ordered {
        case _ where numbers.isEmpty || numbers.count != shown.count: invalidate()
        case let previous? where previous == next: ()
        default:
            shown.forEach { panel in panel.order(.above, relativeTo: Int(window.id.rawValue)) }
            try numbers.forEach { panel throws(WindowServerError) in try connection.setWindowCaptureIgnored(configuration.ignoresScreenCapture, for: CGWindowID(panel)) }
            ordered = next
        }
    }

    // --- [LAYER]

    private func layered(_ drawing: FocusBorderDrawing, around window: WindowSnapshot, level: Int32, in environment: EnvironmentValues, on connection: ServerConnection) -> Surface? {
        let isLayer =
            configuration.prefersLayer && capabilities.contains(.layerContext)
            && drawing.layers.allSatisfy { layer in layer.surface == nil && layer.foil == nil && layer.flakes == nil && layer.heights == nil }
        let line =
            isLayer
            ? RegionLineLayer.Drawing(
                drawing.layers.flatMap(\.styles), in: drawing.canvas.size, along: UnevenRoundedRectangle(cornerRadii: drawing.radii), over: drawing.frame,
                context: EffectContext(environment: environment, colors: drawing.layers.flatMap(\.authoredColors)),
                frameRate: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : drawing.frameRate, activity: environment.renderActivity) : nil
        do throws(WindowServerError) {
            return try line.map { line throws(WindowServerError) in
                let shown =
                    switch surface {
                    case let held?: held
                    case nil: try Surface(drawing, connection: connection, ignoringCapture: configuration.ignoresScreenCapture)
                    }
                try shown.host.updateFrame(drawing.canvas, backingScale: environment.displayScale)
                CATransaction.withoutActions { shown.line.layer.frame = shown.host.layer.bounds }
                shown.line.show(line)
                try shown.host.commit([.level(shown.host.windowID, level), .order(shown.host.windowID, relativeTo: window.id.rawValue, placement: .above)])
                (surface == nil ? shown.host : nil)?.fade(to: 1, lasting: fadeDuration, from: 0)
                return shown
            }
        } catch {
            logger.debug("Focus border surface unavailable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}

struct FocusBorderDrawing: Equatable {
    let canvas: CGRect
    let frame: CGRect
    let radii: RectangleCornerRadii
    let layers: [LayerBody]
    let frameRate: ClosedRange<Float>
    let accent: PerceptualColor?
    let scale: CGFloat
}

struct FocusBorderSurface: View {
    let drawing: FocusBorderDrawing
    let part: CGRect

    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.themeAccent) private var inheritedAccent

    var body: some View {
        let (shift, rate) = (CGSize(width: drawing.canvas.minX - part.minX, height: drawing.canvas.minY - part.minY), drawing.frameRate)
        let frame = drawing.frame.offsetBy(dx: shift.width, dy: shift.height)
        let region = effect_layer_region(frame, radii: drawing.radii)
        let groups = drawing.layers.map { layer in RegionGroup(region, layer: motionPolicy.permitsMotion ? layer : layer.still) }
        let range = CAFrameRateRange(minimum: rate.lowerBound, maximum: rate.upperBound, preferred: rate.upperBound)
        RegionSurface(groups, configuration: MetalSurfaceConfiguration(preferredFrameRateRange: range, presentsWithTransaction: true)).environment(\.layoutDirection, .leftToRight).environment(
            \.themeAccent, drawing.accent.map(AdaptiveColor.init(uniform:)) ?? inheritedAccent)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlaySurface {
    fileprivate func fade(to opacity: Float, lasting duration: CFTimeInterval, from initial: Float? = nil) {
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
