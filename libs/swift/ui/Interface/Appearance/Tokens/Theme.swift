private import AppKit
internal import Color
internal import Foundation
internal import Observation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ThemeUniforms: Equatable, Hashable, Sendable, BitwiseCopyable {
    public let canvas: SIMD4<Float>
    public let surface: SIMD4<Float>
    public let panel: SIMD4<Float>
    public let overlay: SIMD4<Float>
    public let primaryInk: SIMD4<Float>
    public let secondaryInk: SIMD4<Float>
    public let mutedInk: SIMD4<Float>
    public let border: SIMD4<Float>
    public let borderSubtle: SIMD4<Float>
    public let accent: SIMD4<Float>
    public let selection: SIMD4<Float>
    public let scrim: SIMD4<Float>
    public let shadow: SIMD4<Float>
    public let cornerRadius: Float
    public let hairlineWidth: Float
    public let contrastScale: Float
    public let pixelScale: Float

    public init(
        canvas: SIMD4<Float>, surface: SIMD4<Float>, panel: SIMD4<Float>, overlay: SIMD4<Float>, primaryInk: SIMD4<Float>, secondaryInk: SIMD4<Float>, mutedInk: SIMD4<Float>, border: SIMD4<Float>,
        borderSubtle: SIMD4<Float>, accent: SIMD4<Float>, selection: SIMD4<Float>, scrim: SIMD4<Float>, shadow: SIMD4<Float>, cornerRadius: Float, hairlineWidth: Float, contrastScale: Float,
        pixelScale: Float
    ) {
        self.canvas = canvas
        self.surface = surface
        self.panel = panel
        self.overlay = overlay
        self.primaryInk = primaryInk
        self.secondaryInk = secondaryInk
        self.mutedInk = mutedInk
        self.border = border
        self.borderSubtle = borderSubtle
        self.accent = accent
        self.selection = selection
        self.scrim = scrim
        self.shadow = shadow
        self.cornerRadius = cornerRadius
        self.hairlineWidth = hairlineWidth
        self.contrastScale = contrastScale
        self.pixelScale = pixelScale
    }
}

public struct Theme: Equatable, Sendable {
    // --- [PRESETS]

    public static let `default` = Self()
    public static let system = Self(colors: Palette(standardScheme: Palette.default.standardScheme, highContrastScheme: Palette.default.highContrastScheme, accent: .system, usesNativeColors: true))

    // --- [NAMESPACES]

    public var colors: Palette
    public var typography: Typography
    public var spacing: SpacingScale {
        get { (spacingOverride ?? surface.defaultDensity.spacingScale).with(item: metrics.itemSpacing, contentPadding: metrics.contentPadding) }
        set {
            spacingOverride = newValue
            metrics.itemSpacing = nil
            metrics.contentPadding = nil
        }
    }
    public var radii: CornerRadii {
        get { (radiiOverride ?? surface.defaultDensity.cornerRadii).with(fixedRadius: metrics.cornerRadius) }
        set {
            radiiOverride = newValue
            metrics.cornerRadius = nil
        }
    }
    public var elevation: Elevation
    public var motion: MotionScale
    public var surface: SurfaceConfiguration
    public var controls: ControlMetrics
    public var panels: PanelMetrics

    private var spacingOverride: SpacingScale?
    private var radiiOverride: CornerRadii?
    private var metrics = MetricsOverride()

    public init(
        colors: Palette = .default, typography: Typography = Typography(), spacing: SpacingScale? = nil, radii: CornerRadii? = nil, elevation: Elevation = .standard, motion: MotionScale = .standard,
        surface: SurfaceConfiguration = .default, controls: ControlMetrics = .standard, panels: PanelMetrics = .standard
    ) {
        self.colors = colors
        self.typography = typography
        self.spacingOverride = spacing
        self.radiiOverride = radii
        self.elevation = elevation
        self.motion = motion
        self.surface = surface
        self.controls = controls
        self.panels = panels
    }

    public init(accent: SwiftUI.Color) {
        var palette = Self.system.colors
        palette.accentSource = .fixed(AdaptiveColor(accent))
        self.init(colors: palette)
    }

    public func surfaceShape(_ tier: SurfaceRadiusTier) -> ConcentricRectangle { ConcentricRectangle(corners: cornerPolicy(for: tier).cornerStyle, isUniform: true) }

    mutating func apply(_ updates: MetricsOverride) {
        switch updates.density {
        case let density?:
            surface.defaultDensity = density
            spacingOverride = nil
            radiiOverride = nil
        case nil: break
        }
        metrics = MetricsOverride(
            itemSpacing: updates.itemSpacing ?? metrics.itemSpacing, contentPadding: updates.contentPadding ?? metrics.contentPadding, cornerRadius: updates.cornerRadius ?? metrics.cornerRadius)
        surface.usesConcentricCorners = surface.usesConcentricCorners && updates.cornerRadius == nil
    }

    func cornerPolicy(for tier: SurfaceRadiusTier) -> SurfaceCornerPolicy {
        let radius = radii.value(for: tier)
        return surface.usesConcentricCorners ? .concentricMinimum(radius) : .fixed(radius)
    }

    public func uniforms(colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard, pixelLength: CGFloat = 0.5) -> ThemeUniforms {
        var environment = AdaptiveColor.environment(for: colorScheme, contrast: contrast)
        environment.displayScale = pixelLength.isFinite && pixelLength > 0 ? 1.0 / pixelLength : 1.0
        return uniforms(in: environment)
    }

    public func uniforms(in environment: EnvironmentValues) -> ThemeUniforms {
        let channel = { (role: Palette.Role) in colors[role].color(in: environment).linearDisplayP3SIMD4 }
        let pixelLength = environment.pixelLength
        let contrast = environment.colorSchemeContrast
        let validPixelLength = pixelLength.isFinite && pixelLength > 0 ? pixelLength : 1.0
        return ThemeUniforms(
            canvas: channel(.canvas), surface: channel(.surface), panel: channel(.panel), overlay: channel(.overlay), primaryInk: channel(.primary), secondaryInk: channel(.secondary),
            mutedInk: channel(.muted), border: channel(.border), borderSubtle: channel(.borderSubtle), accent: channel(.accent), selection: channel(.selection), scrim: channel(.scrim),
            shadow: channel(.shadow), cornerRadius: Float(radii.panel), hairlineWidth: Float(hairlineStrokeWidth(pixelLength: validPixelLength, contrast: contrast)),
            contrastScale: contrast == .increased ? 1.5 : 1.0, pixelScale: Float(1.0 / validPixelLength))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable private final class SystemColorObserver {
    static let shared = SystemColorObserver()

    private(set) var colors: Palette.SystemColors

    @ObservationIgnored private var tokens: [NotificationCenter.ObservationToken] = []

    private init() {
        colors = Palette.SystemColors(accent: Self.sample())
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(of: NSColor.self, for: .systemColorsDidChange) { [weak self] _ in self?.refresh() },
            center.addObserver(of: NSApplication.self, for: .didBecomeActive) { [weak self] _ in self?.refresh() }
        ]
    }

    private func refresh() { colors = Palette.SystemColors(accent: Self.sample(), reusing: colors) }

    private static func sample() -> AdaptiveColor {
        let fallback = AdaptiveColor(SwiftUI.Color(nsColor: .controlAccentColor))
        func color(in name: NSAppearance.Name, fallback: PerceptualColor) -> PerceptualColor {
            var sample: PerceptualColor?
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance { sample = PerceptualColor(cgColor: NSColor.controlAccentColor.cgColor) }
            return sample ?? fallback
        }
        return AdaptiveColor(
            light: color(in: .aqua, fallback: fallback.light), dark: color(in: .darkAqua, fallback: fallback.dark),
            lightIncreasedContrast: color(in: .accessibilityHighContrastAqua, fallback: fallback.lightIncreasedContrast),
            darkIncreasedContrast: color(in: .accessibilityHighContrastDarkAqua, fallback: fallback.darkIncreasedContrast))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry package var configuredTheme: Theme = .system
    @Entry public var themeAccent: AdaptiveColor?
    @Entry var systemColors: Palette.SystemColors?

    public var theme: Theme {
        get {
            var effective = configuredTheme
            effective.colors.systemColors = systemColors
            effective.colors.scopedAccent = themeAccent
            return effective
        }
        set {
            var configured = newValue
            configured.colors.systemColors = nil
            configured.colors.scopedAccent = nil
            configuredTheme = configured
        }
    }
}

private struct SystemColorHost: ViewModifier { func body(content: Content) -> some View { content.environment(\.systemColors, SystemColorObserver.shared.colors) } }

private struct MotionPolicyScope: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let reduced = theme.motion.reducedCrossfadeAnimation
        content.transaction { transaction in policy.apply(to: &transaction, reducedAnimation: reduced) }
    }
}

private struct MotionAnimationModifier<Value: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.theme) private var theme

    let animation: (MotionScale) -> Animation?
    let value: Value
    let fallback: MotionFallback
    let isTracking: Bool

    func body(content: Content) -> some View {
        let scale = theme.motion
        let requested = animation(scale)
        let reduced = scale.reducedCrossfadeAnimation
        return content.transaction(value: value) { transaction in
            transaction = policy.resolving(transaction, animation: requested, fallback: fallback, isTracking: isTracking, reducedAnimation: reduced)
        }
    }
}

extension View {
    package func observingSystemColors() -> some View { modifier(SystemColorHost()) }

    public func motionPolicy(_ policy: MotionPolicy) -> some View { modifier(MotionPolicyScope()).transformEnvironment(\.requestedMotionPolicy) { inherited in inherited = max(inherited, policy) } }

    public func motionAnimation(_ token: MotionScale.Token, value: some Equatable, fallback: MotionFallback = .fade, isTracking: Bool = false) -> some View {
        modifier(MotionAnimationModifier(animation: { scale in scale.spring(for: token).map { .spring($0) } }, value: value, fallback: fallback, isTracking: isTracking))
    }

    public func motionAnimation(_ animation: Animation?, value: some Equatable, fallback: MotionFallback = .fade, isTracking: Bool = false) -> some View {
        modifier(MotionAnimationModifier(animation: { _ in animation }, value: value, fallback: fallback, isTracking: isTracking))
    }
}
