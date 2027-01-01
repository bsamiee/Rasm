public import Color
internal import ColorUI
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Theme: Equatable, Sendable {
    public static let `default` = Self()
    public static let system = Self(colors: .system)

    public var colors: Palette = .default
    public var typography: Typography = .init()
    public var codeTraits: [SyntaxRole: InlinePresentationIntent] = [:]
    public var spacing: SpacingScale = .compact
    public var radii: CornerRadii = .compact
    public var elevation: Elevation = .init()
    public var motion: Motion = .init()
    public var surface: SurfaceStyle = .init()
    public var controls: ControlMetrics = .init()
    public var panels: PanelMetrics = .init()
    public var avatar: AvatarMetrics = .init()
    public var badge: BadgeMetrics = .init()
    public var failureIcon: SymbolSource = .system("exclamationmark.circle")
    public var statusSymbols: [SolvedColorScheme.Role: SymbolSource] = [
        .info: .system("info.circle.fill"), .success: .system("checkmark.circle.fill"), .warning: .system("exclamationmark.triangle.fill"), .destructive: .system("xmark.octagon.fill")
    ]
    public var marquee: Marquee = .init()
    public var notice: NoticeMetrics = .init()
    public var placeholder: PlaceholderMetrics = .init()
    public var progress: ProgressMetrics = .init()
    public var steps: StepProgressMetrics = .init()
    public var glyphSize: CGFloat? = nil
    public var calendar: CalendarMetrics = .init()
    public var board: BoardMetrics = .init()
    public var carousel: CarouselMetrics = .init()
    public var grid: GridMetrics = .init()
    public var field: FieldMetrics = .init()
    public var filterBar: FilterBarMetrics = .init()
    public var symbolToggle: SymbolToggleMetrics = .init()
    public var adjustment: AdjustmentMetrics = .init()
    public var slider: SliderMetrics = .init()
    public var rulerDial: RulerDialMetrics = .init()
    public var rating: RatingMetrics = .init()
    public var colorEditor: ColorEditorMetrics = .init()
    public var gradientEditor: GradientEditorMetrics = .init()
    public var gridPicker: GridPickerMetrics = .init()
    public var symbolPicker: SymbolPickerMetrics = .init()
    public var statusItem: StatusItemMetrics = .init()
    public var menu: MenuMetrics = .init()

    public mutating func apply(_ density: Density) { (spacing, radii) = density.metrics }

    mutating func apply(_ metrics: MetricsOverride) {
        (spacing, radii) = metrics.density?.metrics ?? (spacing, radii)
        spacing.item = metrics.itemSpacing ?? spacing.item
        spacing.contentPadding = metrics.contentPadding ?? spacing.contentPadding
        metrics.radii.forEach { tier, radius in radii[tier] = radius }
        elevation.shadows.merge(metrics.shadows) { _, own in own }
    }

    public func surfaceShape(_ tier: CornerRadii.Tier) -> ConcentricRectangle { ConcentricRectangle(corners: cornerStyle(for: tier).edgeCornerStyle, isUniform: true) }
    func cornerStyle(for tier: CornerRadii.Tier) -> CornerRadii.Style { surface.isConcentric ? .concentricMinimum(radii[tier]) : .fixed(radii[tier]) }

    public func uniforms(in environment: EnvironmentValues, increasedContrastScale: Float = 1.5) -> ThemeUniforms {
        let palette = colors.resolved(in: environment)
        let contrast = environment.colorSchemeContrast
        return ThemeUniforms(
            palette: palette, cornerRadius: Float(radii.panel), hairlineWidth: Float(controls.hairlineWidth(pixelLength: environment.pixelLength, contrast: contrast)),
            contrastScale: contrast == .increased ? increasedContrastScale : 1, pixelScale: Float(environment.displayScale))
    }
}

extension Theme {
    public init(accent: SwiftUI.Color) {
        self = .system
        colors.accentSource = .fixed(AdaptiveColor(accent))
    }
}

public struct ThemeUniforms: Hashable, Sendable {
    public let colors: [SolvedColorScheme.Role: PerceptualColor]
    public let overrides: [SolvedColorScheme.Role: SIMD4<Float>]
    public let cornerRadius: Float
    public let hairlineWidth: Float
    public let contrastScale: Float
    public let pixelScale: Float

    public init(palette: ResolvedPalette, overrides: [SolvedColorScheme.Role: SIMD4<Float>] = [:], cornerRadius: Float, hairlineWidth: Float, contrastScale: Float, pixelScale: Float) {
        (colors, self.overrides) = (palette.colors, overrides)
        (self.cornerRadius, self.hairlineWidth) = (cornerRadius, hairlineWidth)
        (self.contrastScale, self.pixelScale) = (contrastScale, pixelScale)
    }
}

@MainActor final class ChangedTheme {
    private var kept: Theme?

    func applying(_ change: (inout Theme) -> Void, to inherited: Theme) -> Theme {
        var changed = inherited
        change(&changed)
        switch kept {
        case let kept? where kept == changed: return kept
        default:
            kept = changed
            return changed
        }
    }
}

private struct ThemeChange: ViewModifier {
    @Environment(\.configuredTheme) private var inherited

    @State private var theme = ChangedTheme()

    let change: (inout Theme) -> Void

    func body(content: Content) -> some View {
        let changed = theme.applying(change, to: inherited)
        content.environment(\.configuredTheme, changed).transformEnvironment(\.controlSize) { size in size = changed.typography.controlSize(for: size) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var configuredTheme = Theme.system
    @Entry public var themeAccent: AdaptiveColor?

    public var theme: Theme {
        get {
            var effective = configuredTheme
            effective.colors = scoped(effective.colors)
            return effective
        }
        set {
            var authored = newValue
            (authored.colors.systemColors, authored.colors.scopedAccent) = (nil, nil)
            configuredTheme = authored
        }
    }

    private func scoped(_ palette: consuming Palette) -> Palette {
        (palette.systemColors, palette.scopedAccent) = (systemColors, themeAccent)
        return palette
    }

    public var resolvedAppearance: ResolvedAppearance { ResolvedAppearance(environment: self) }
    public var resolvedPalette: ResolvedPalette { scoped(configuredTheme.colors).resolved(in: self) }
    public var hairlineWidth: CGFloat { configuredTheme.controls.hairlineWidth(pixelLength: pixelLength, contrast: colorSchemeContrast) }
    public var focusRingWidth: CGFloat { configuredTheme.controls.focusRingWidth(for: colorSchemeContrast) }
}

extension View { public func theme(_ change: @escaping (inout Theme) -> Void) -> some View { modifier(ThemeChange(change: change)) } }

extension SolvedColorScheme.Role: ShapeStyle { public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { environment.resolvedPalette[self].resolved } }

extension ShapeStyle where Self == SolvedColorScheme.Role { public static func theme(_ role: SolvedColorScheme.Role) -> Self { role } }
