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
        let primary = primaryColor ?? EnvironmentValues().resolvedPalette[.accent]
        let secondary = secondaryColor ?? primary
        let white = PerceptualColor.white.withAlpha(primary.alpha)
        func blend(_ start: PerceptualColor, _ end: PerceptualColor, by ratio: Double) -> PerceptualColor { start.mixed(with: end, ratio: ratio, in: .linear, premultiplied: false) }
        let drawn: (line: effect_layer_line, cyclesPerSecond: Double, colors: [PerceptualColor]) =
            switch style {
            case .solid: (.solid, 0, [primary])
            case .rotatingGradient: (.rotating, 1, [primary, secondary])
            case .aurora: (.aurora, 0.25, [blend(primary, .clear, by: 0.55), blend(primary, white, by: 0.55)])
            case .sheen: (.sheen.with { ($0.wave.pulse.rise, $0.wave.pulse.fall) = (sheenWidth / 2, sheenWidth / 2) }, 0.5, [primary, secondary])
            case .ring: (.ring, 0, [secondary, primary])
            case .glow: (.glowPreset, 0, [blend(primary, glowColor ?? primary, by: 0.35)])
            case .dashed: (.dashed.with { ($0.wave.period, $0.wave.pulse.hold) = (dashPattern ?? DashPattern()).resolved }, 0, [primary])
            case .breathingGlow: (.breathing, 0.5, [primary, blend(primary, glowColor ?? primary, by: 0.65)])
            case .cornerBrackets: (.brackets, 0, [primary])
            case .neonPulse: (.neon, 1, [blend(primary, white, by: 0.1), blend(secondary, white, by: 0.25)])
            case .liquidShimmer: (.shimmer, 0.4, [primary, secondary])
            case .chromaticRim: (.chromatic, 0, [primary, secondary])
            case .magneticSnap: (.snap, 1, [primary, secondary])
            }
        let halo = glowRadius.finiteLength ?? (drawn.line.glow.z > 0 ? thickness * haloThicknessMultiplier : 0)
        let rim = softRim ? thickness * softRimThicknessMultiplier : 0
        let ramp = colorRamp.flatMap { $0.stops.isEmpty ? nil : $0 }
        var line = drawn.line
        let phase = phaseInTurns.flatMap { turns in turns.isFinite ? turns : nil } ?? 0
        line.phase = phase - phase.rounded(.down)
        line.light *= 1 + hdrBoost
        line.standing = ramp != nil && drawn.colors.count == 1 ? 1 : 0
        let rate = (cyclesPerSecond.map(Double.init) ?? drawn.cyclesPerSecond).clamped(fallback: drawn.cyclesPerSecond) * Double(animationSpeed)
        let colors = ramp ?? ColorGradient(colors: drawn.colors, interpolation: .linear)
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
        return layers.lazy.map { layer in RegionGroup(whole, layer: layer).spread(in: context) }.max().flatMap { spread in
            let margin = spread + appearance.overscan(pixelLength: context.pixelLength)
            let canvas = window.frame.insetBy(dx: -margin, dy: -margin).pixelAligned(scale: scale)
            let frame = window.frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
            let ceiling = refreshInterval.flatMap { $0 > .zero ? max(1, Float(Duration.seconds(1) / $0)) : nil }
            let rate = ceiling.map { frameRate.clamped(to: 1...$0) } ?? frameRate
            return canvas.isFiniteNonEmpty ? FocusBorderDrawing(canvas: canvas, frame: frame, radii: radii, layers: layers, frameRate: rate, accent: accent, scale: scale) : nil
        }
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
    @MainActor private enum Presentation {
        case layer(OverlaySurface, RegionLineLayer)
        case panels(level: Int32, windows: [CGWindowID: SurfacePanelWindow], canvas: CGRect?)

        var canvas: CGRect? {
            switch self {
            case .layer(let host, _): host.frame
            case .panels(_, let windows, let canvas): windows.first.flatMap { id, window in window.windowNumber == Int(id) ? canvas : nil }
            }
        }
    }

    @MainActor private struct Target {
        var window: WindowSnapshot
        let connection: ServerConnection
        let display: Display
        let displays: [Display]
        let accent: PerceptualColor?
        let ignoresScreenCapture: Bool
        var presentation: Presentation?

        func record() throws(WindowServerError) -> WindowRecord { try WindowServerSession.confirm(window, in: connection.window(id: window.id.rawValue, reading: [])) }
    }

    private let logger = Logger(subsystem: "WindowControl", category: "FocusBorder")
    private var configuration: FocusBorderConfiguration
    private let appearance: OverlayAppearance
    private let capabilities: Set<OverlayCapability>
    private let panels: OverlayPanels<FocusBorderSurface>
    private let lost: @MainActor () -> Void
    private var target: Target?
    private var movement: FramePacer?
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
        panels = OverlayPanels { SurfacePanel(profile: .hudOverlay(), theme: appearance.theme ?? .system, host: host) }
        let workspace = NSWorkspace.shared
        appearanceObservers = [
            workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSColor.self, for: .systemColorsDidChange) { [weak self] _ in self?.refreshAppearance() },
            NotificationCenter.default.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { [weak self] _ in self?.refreshAppearance() }
        ]
    }

    // --- [PRESENTATION] ----------------------------------------------------------------

    func configure(_ configuration: FocusBorderConfiguration) throws(WindowServerError) {
        let previous = exchange(&self.configuration, with: configuration)
        self.configuration.clamp()
        do throws(WindowServerError) { try redraw() } catch {
            self.configuration = previous
            throw error
        }
    }

    func show(_ window: WindowSnapshot, on connection: ServerConnection, displays: [Display], accent: PerceptualColor? = nil) throws(WindowServerError) {
        let attached = displays.filter(\.canPresent)
        switch attached[id: window.displayID] {
        case nil: invalidate()
        case let display?:
            var next = Target(window: window, connection: connection, display: display, displays: attached, accent: accent, ignoresScreenCapture: configuration.ignoresScreenCapture)
            let scales = attached.lazy.filter { $0.bounds.intersects(window.frame) }.map(\.drawingScale)
            var environment = appearance.environment(scale: scales.max() ?? display.drawingScale)
            environment.themeAccent = accent.map(AdaptiveColor.init(uniform:))
            environment.renderActivity = environment.renderActivityPolicy.activity(under: PowerMonitor.shared.load())
            let colored = configuration.colored(accent: accent, in: environment)
            let drawing = colored.drawing(around: window, appearance: appearance, accent: accent, scale: environment.displayScale, refreshInterval: display.refreshInterval)
            switch (target, drawing) {
            case (_, nil): hide(animated: false)
            case (let prior?, _) where prior.connection !== connection || !prior.window.matches(window) || prior.display != display || !display.configuration.isCurrentAttachment: hide(animated: false)
            default: break
            }
            do throws(WindowServerError) {
                next.presentation = try drawing.map { drawing throws(WindowServerError) in
                    let level = try next.record().level
                    try WindowServerError.require(!display.isRetired, .cancelled)
                    return switch layered(drawing, around: window, level: level, in: environment) {
                    case let layer?: layer
                    case nil: try present(drawing, for: next, level: level)
                    }
                }
                target = next
            } catch {
                invalidate()
                throw error
            }
        }
    }

    func hide(animated: Bool = true) {
        movement = nil
        switch target.take()?.presentation {
        case .layer(let host, _) where animated: host.fade(to: 0, lasting: fadeDuration)
        case .layer, .panels, nil: ()
        }
        panels.dismiss(animated: animated)
    }

    private func redraw() throws(WindowServerError) {
        switch target {
        case let current? where current.display.configuration.isCurrentAttachment: try show(current.window, on: current.connection, displays: current.displays, accent: current.accent)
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

    private func refreshAppearance() { do throws(WindowServerError) { try redraw() } catch { logger.debug("Focus border appearance refresh skipped: \(String(describing: error), privacy: .public)") } }

    // --- [MOVEMENT] --------------------------------------------------------------------

    @discardableResult func follows(_ window: WindowSnapshot) -> Bool {
        movement =
            switch target {
            case let current? where current.presentation != nil && current.window.matches(window) && current.display.id == window.displayID && current.display.configuration.isCurrentAttachment:
                movement
                    ?? current.display.id.screen.map { screen in
                        let pacer = FramePacer { [weak self] _ in self?.follow() }
                        pacer.attach(to: screen)
                        return pacer
                    }
            case .some, nil: nil
            }
        return movement != nil
    }

    func place(_ frame: CGRect, alongside operations: [WindowTransactionOperation], on connection: ServerConnection) throws(WindowServerError) {
        do throws(WindowServerError) {
            switch (target, target?.presentation) {
            case (let current?, let presentation?) where current.connection === connection && (current.window.frame != frame || current.display.isRetired):
                let (previous, display) = (current.window.frame, current.display)
                let moved = presentation.canvas.flatMap { canvas -> CGRect? in
                    let shifted = canvas.offsetBy(dx: frame.minX - previous.minX, dy: frame.minY - previous.minY)
                    return previous.size == frame.size && display.configuration.isCurrentAttachment && display.bounds.contains(canvas) && display.bounds.contains(shifted) ? shifted : nil
                }
                switch (presentation, moved) {
                case (.layer(let host, _), let moved?): try host.updateFrame(moved, alongside: operations)
                case (.panels(let level, let windows, _), let moved?):
                    try connection.performTransaction(operations + windows.keys.map { .move($0, to: moved.origin) })
                    target?.presentation = .panels(level: level, windows: windows, canvas: moved)
                case (_, nil):
                    try connection.performTransaction(operations)
                    switch current.displays.display(holding: frame, preferring: display.id) {
                    case let destination? where display.configuration.isCurrentAttachment && destination.configuration.isCurrentAttachment:
                        let window = current.window.with { ($0.frame, $0.displayID) = (frame, destination.id) }
                        try show(window, on: connection, displays: current.displays, accent: current.accent)
                        return
                    default:
                        invalidate()
                        return
                    }
                }
                target?.window.frame = frame
            default: try connection.performTransaction(operations)
            }
        } catch where target?.connection === connection {
            invalidate()
            throw error
        }
    }

    private func follow() {
        do throws(WindowServerError) {
            switch target {
            case let current? where current.display.configuration.isCurrentAttachment:
                switch try current.record().bounds {
                case current.window.frame: movement = nil
                case let frame where frame.isFiniteNonEmpty: try place(frame, alongside: [], on: current.connection)
                default: invalidate()
                }
            case .some: invalidate()
            case nil: movement = nil
            }
        } catch {
            logger.debug("Focus border movement unavailable: \(String(describing: error), privacy: .public)")
            switch target {
            case .some: invalidate()
            case nil: break
            }
        }
    }

    // --- [PANELS] ----------------------------------------------------------------------

    private func present(_ drawing: FocusBorderDrawing, for next: Target, level: Int32) throws(WindowServerError) -> Presentation {
        let parts = next.displays.compactMap { display -> (display: Display, frame: CGRect)? in
            let margin = appearance.overscan(pixelLength: max(0, 1 / display.drawingScale - 1 / drawing.scale))
            let frame = drawing.canvas.insetBy(dx: -margin, dy: -margin).intersection(display.bounds)
            return frame.isFiniteNonEmpty ? (display, frame) : nil
        }
        var profile = PanelProfile.hudOverlay(level: NSWindow.Level(rawValue: Int(level)))
        profile.transition = SurfaceTransitionConfiguration(openDuration: configuration.fadeDuration, closeDuration: configuration.fadeDuration, closedScale: 1, curve: .easeInOut)
        let shown = panels.show(parts, as: profile) { part in FocusBorderSurface(drawing: drawing, part: part) }
        try WindowServerError.require(!shown.isEmpty && shown.count == parts.count, .noBackingStore)
        let samePolicy = target?.ignoresScreenCapture == next.ignoresScreenCapture
        let windows = try shown.map { panel throws(WindowServerError) -> (CGWindowID, SurfacePanelWindow) in
            let window = try WindowServerError.require(panel.panelWindow, or: .noBackingStore)
            let id = CGWindowID(exactly: window.windowNumber) ?? kCGNullWindowID
            try WindowServerError.require(id != kCGNullWindowID, .noBackingStore)
            switch target?.presentation {
            case .panels(level, let ordered, _) where samePolicy && ordered[id] === window && target?.window.stackingOrder == next.window.stackingOrder: return (id, window)
            case .panels(_, let ordered, _) where samePolicy && ordered[id] === window: break
            default: try next.connection.setWindowCaptureIgnored(next.ignoresScreenCapture, for: id)
            }
            window.order(.above, relativeTo: Int(next.window.id.rawValue))
            return (id, window)
        }
        let whole = parts.count == 1 && parts.first?.display == next.display && parts.first?.frame == drawing.canvas
        let canvas = whole && capabilities.contains(.windowMove) ? next.display.placement(of: drawing.canvas)?.quartz : nil
        return .panels(level: level, windows: Dictionary(windows, uniquingKeysWith: { _, last in last }), canvas: canvas)
    }

    // --- [LAYER] -----------------------------------------------------------------------

    private func layered(_ drawing: FocusBorderDrawing, around window: WindowSnapshot, level: Int32, in environment: EnvironmentValues) -> Presentation? {
        let eligible =
            configuration.prefersLayer && capabilities.contains(.layerContext)
            && drawing.layers.allSatisfy { layer in layer.surface == nil && layer.foil == nil && layer.flakes == nil && layer.heights == nil }
        let content =
            eligible
            ? RegionLineLayer.Drawing(
                drawing.layers.flatMap(\.styles), in: drawing.canvas.size, along: UnevenRoundedRectangle(cornerRadii: drawing.radii), over: drawing.frame,
                context: EffectContext(environment: environment, colors: drawing.layers.flatMap(\.authoredColors)),
                frameRate: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : drawing.frameRate, activity: environment.renderActivity) : nil
        do throws(WindowServerError) {
            return try content.map { content throws(WindowServerError) in
                func ordering(_ id: CGWindowID) -> [WindowTransactionOperation] { [.level(id, level), .order(id, relativeTo: window.id.rawValue, placement: .above)] }
                @MainActor func draw(_ line: RegionLineLayer, on host: OverlaySurface) -> Presentation {
                    CATransaction.withoutActions { line.layer.frame = host.layer.bounds }
                    line.show(content)
                    return .layer(host, line)
                }
                let ignoringCapture = configuration.ignoresScreenCapture
                switch target?.presentation {
                case .layer(let host, let line):
                    switch target {
                    case let current? where current.ignoresScreenCapture != ignoringCapture: try host.setIgnoreForScreenCapture(ignoringCapture)
                    case .some, nil: ()
                    }
                    try host.updateFrame(drawing.canvas, backingScale: drawing.scale, alongside: ordering(host.windowID))
                    return draw(line, on: host)
                case .panels, nil:
                    let host = try OverlaySurface(frame: drawing.canvas, backingScale: drawing.scale, ignoreForScreenCapture: ignoringCapture)
                    let line = RegionLineLayer()
                    host.layer.addSublayer(line.layer)
                    let shown = draw(line, on: host)
                    try host.commit(ordering(host.windowID))
                    panels.dismiss(animated: false)
                    host.fade(to: 1, lasting: fadeDuration, from: 0)
                    return shown
                }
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
