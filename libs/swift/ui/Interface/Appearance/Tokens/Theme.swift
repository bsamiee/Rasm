public import Color
private import Containers
public import CoreFoundation
public import SwiftUI
private import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct ResolvedTheme: Equatable, Sendable {
    public let appearance: ResolvedAppearance
    public let palette: ResolvedPalette
    public let uniforms: ThemeUniforms
    public let spacing: SpacingScale
    public let radii: CornerRadii
    public let elevation: Elevation
    public let motion: MotionScale
    public let surface: SurfaceConfiguration
    public let controls: ControlMetrics
    public let panels: PanelMetrics
    public let typography: Typography
    public let hairlineWidth: CGFloat
    public let focusRingWidth: CGFloat

    public func color(for role: Palette.Role) -> PerceptualColor { palette[role] }

    public func wash(for wash: Palette.InteractionWash) -> PerceptualColor { palette[wash] }

    public func font(for role: Typography.Role) -> Font { typography.font(for: role) }
}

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
    // --- [STORAGE]

    private struct Values: Equatable, Sendable {
        var typography: Typography
        var elevation: Elevation
        var motion: MotionScale
        var surface: SurfaceConfiguration
        var controls: ControlMetrics
        var panels: PanelMetrics
        var spacing: SpacingScale?
        var radii: CornerRadii?
        var metrics = MetricsOverride()
    }

    private struct ResolutionKey: Hashable, Sendable {
        let paletteRevision: UInt64
        let appearance: ResolvedAppearance
    }

    private final class Storage: Equatable, Sendable {
        let values: Values
        let spacing: SpacingScale
        let radii: CornerRadii
        private let resolvedCache = Mutex(BoundedCache<ResolutionKey, ResolvedTheme>(capacity: 16))

        init(_ values: Values) {
            self.values = values
            spacing = (values.spacing ?? values.surface.defaultDensity.spacingScale).with(item: values.metrics.itemSpacing, contentPadding: values.metrics.contentPadding)
            radii = (values.radii ?? values.surface.defaultDensity.cornerRadii).with(fixedRadius: values.metrics.cornerRadius)
        }

        func resolved(for palette: ResolvedPalette, appearance: ResolvedAppearance) -> ResolvedTheme {
            let key = ResolutionKey(paletteRevision: palette.revision, appearance: appearance)
            return resolvedCache.withLock { cache in cache.touch(key) }
                ?? {
                    let channel = { (role: Palette.Role) in palette[role].linearDisplayP3SIMD4 }
                    let validPixelLength = appearance.pixelLength.isFinite && appearance.pixelLength > 0 ? appearance.pixelLength : 1.0
                    let hairline = hairlineStrokeWidth(pixelLength: validPixelLength, contrast: appearance.contrast)
                    let uniforms = ThemeUniforms(
                        canvas: channel(.canvas), surface: channel(.surface), panel: channel(.panel), overlay: channel(.overlay), primaryInk: channel(.primary),
                        secondaryInk: channel(.secondary), mutedInk: channel(.muted), border: channel(.border), borderSubtle: channel(.borderSubtle), accent: channel(.accent),
                        selection: channel(.selection), scrim: channel(.scrim), shadow: channel(.shadow), cornerRadius: Float(radii.panel), hairlineWidth: Float(hairline),
                        contrastScale: appearance.contrast == .increased ? 1.5 : 1.0, pixelScale: Float(1.0 / validPixelLength))
                    let resolved = ResolvedTheme(
                        appearance: appearance, palette: palette, uniforms: uniforms, spacing: spacing, radii: radii, elevation: values.elevation, motion: values.motion, surface: values.surface,
                        controls: values.controls, panels: values.panels, typography: values.typography, hairlineWidth: hairline,
                        focusRingWidth: values.controls.focusRingWidth(for: appearance.contrast))
                    resolvedCache.withLock { cache in cache[key] = resolved }
                    return resolved
                }()
        }

        static func == (lhs: Storage, rhs: Storage) -> Bool { lhs === rhs || lhs.values == rhs.values }
    }

    private var storage: Storage

    private var values: Values {
        get { storage.values }
        set { storage = Storage(newValue) }
    }

    // --- [PRESETS]

    public static let `default` = Self()
    public static let system = Self(colors: .system)

    // --- [NAMESPACES]

    public var colors: Palette
    public var typography: Typography {
        get { values.typography }
        set { values.typography = newValue }
    }
    public var spacing: SpacingScale {
        get { storage.spacing }
        set {
            var updated = values
            updated.spacing = newValue
            updated.metrics.itemSpacing = nil
            updated.metrics.contentPadding = nil
            values = updated
        }
    }
    public var radii: CornerRadii {
        get { storage.radii }
        set {
            var updated = values
            updated.radii = newValue
            updated.metrics.cornerRadius = nil
            values = updated
        }
    }
    public var elevation: Elevation {
        get { values.elevation }
        set { values.elevation = newValue }
    }
    public var motion: MotionScale {
        get { values.motion }
        set { values.motion = newValue }
    }
    public var surface: SurfaceConfiguration {
        get { values.surface }
        set { values.surface = newValue }
    }
    public var controls: ControlMetrics {
        get { values.controls }
        set { values.controls = newValue }
    }
    public var panels: PanelMetrics {
        get { values.panels }
        set { values.panels = newValue }
    }

    public init(
        colors: Palette = .default, typography: Typography = Typography(), spacing: SpacingScale? = nil, radii: CornerRadii? = nil, elevation: Elevation = .standard, motion: MotionScale = .standard,
        surface: SurfaceConfiguration = .default, controls: ControlMetrics = .standard, panels: PanelMetrics = .standard
    ) {
        self.colors = colors
        storage = Storage(Values(typography: typography, elevation: elevation, motion: motion, surface: surface, controls: controls, panels: panels, spacing: spacing, radii: radii))
    }

    public init(accent: SwiftUI.Color) {
        var palette = Palette.system
        palette.accentSource = .fixed(AdaptiveColor(accent))
        self.init(colors: palette)
    }

    public func surfaceShape(_ tier: SurfaceRadiusTier) -> ConcentricRectangle { ConcentricRectangle(corners: cornerPolicy(for: tier).cornerStyle, isUniform: true) }

    mutating func apply(_ updates: MetricsOverride) {
        var updated = values
        switch updates.density {
        case let density?:
            updated.surface.defaultDensity = density
            updated.spacing = nil
            updated.radii = nil
        case nil: break
        }
        updated.metrics = MetricsOverride(
            itemSpacing: updates.itemSpacing ?? updated.metrics.itemSpacing, contentPadding: updates.contentPadding ?? updated.metrics.contentPadding,
            cornerRadius: updates.cornerRadius ?? updated.metrics.cornerRadius)
        updated.surface.usesConcentricCorners = updated.surface.usesConcentricCorners && updates.cornerRadius == nil
        values = updated
    }

    func cornerPolicy(for tier: SurfaceRadiusTier) -> SurfaceCornerPolicy {
        let radius = radii.value(for: tier)
        return surface.usesConcentricCorners ? .concentricMinimum(radius) : .fixed(radius)
    }

    public func resolved(for appearance: ResolvedAppearance) -> ResolvedTheme { storage.resolved(for: colors.resolved(for: appearance), appearance: appearance) }

    public func resolved(in environment: EnvironmentValues) -> ResolvedTheme { storage.resolved(for: colors.resolved(in: environment), appearance: ResolvedAppearance(environment: environment)) }

    public func uniforms(colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard, pixelLength: CGFloat = 0.5) -> ThemeUniforms {
        let scale = pixelLength.isFinite && pixelLength > 0 ? 1.0 / pixelLength : 1.0
        return resolved(for: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast, displayScale: scale)).uniforms
    }

    public func uniforms(in environment: EnvironmentValues) -> ThemeUniforms { resolved(in: environment).uniforms }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry package var configuredTheme: Theme = .system
    @Entry public var themeAccent: AdaptiveColor?
    @Entry public var colorSchemeContrastOverride: ColorSchemeContrast?

    public var effectiveColorSchemeContrast: ColorSchemeContrast { colorSchemeContrastOverride ?? colorSchemeContrast }

    public var resolvedAppearance: ResolvedAppearance { ResolvedAppearance(environment: self) }

    public var resolvedTheme: ResolvedTheme { theme.resolved(in: self) }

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

private struct MotionPolicyScope: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.configuredTheme.motion) private var motion

    func body(content: Content) -> some View {
        let reduced = motion.reducedCrossfadeAnimation
        content.transaction { transaction in policy.apply(to: &transaction, reducedAnimation: reduced) }
    }
}

private struct MotionAnimationModifier<Value: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.configuredTheme.motion) private var motion

    let animation: (MotionScale) -> Animation?
    let value: Value
    let fallback: MotionFallback
    let isTracking: Bool

    func body(content: Content) -> some View {
        let requested = animation(motion)
        let reduced = motion.reducedCrossfadeAnimation
        return content.transaction(value: value) { transaction in
            transaction = policy.resolving(transaction, animation: requested, fallback: fallback, isTracking: isTracking, reducedAnimation: reduced)
        }
    }
}

extension View {
    public func colorSchemeContrastOverride(_ contrast: ColorSchemeContrast?) -> some View { environment(\.colorSchemeContrastOverride, contrast) }

    public func motionPolicy(_ policy: MotionPolicy) -> some View { modifier(MotionPolicyScope()).transformEnvironment(\.requestedMotionPolicy) { inherited in inherited = max(inherited, policy) } }

    public func motionAnimation(_ token: MotionScale.Token, value: some Equatable, fallback: MotionFallback = .fade, isTracking: Bool = false) -> some View {
        modifier(MotionAnimationModifier(animation: { scale in scale.spring(for: token).map { .spring($0) } }, value: value, fallback: fallback, isTracking: isTracking))
    }

    public func motionAnimation(_ animation: Animation?, value: some Equatable, fallback: MotionFallback = .fade, isTracking: Bool = false) -> some View {
        modifier(MotionAnimationModifier(animation: { _ in animation }, value: value, fallback: fallback, isTracking: isTracking))
    }
}
