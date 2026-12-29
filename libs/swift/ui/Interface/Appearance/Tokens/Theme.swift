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
    public var spacing: SpacingScale = .regular
    public var radii: CornerRadii = .regular
    public var elevation: Elevation = .init()
    public var motion: Motion = .init()
    public var surface: SurfaceStyle = .init()
    public var controls: ControlMetrics = .init()
    public var panels: PanelMetrics = .init()
    public var avatar: AvatarMetrics = .init()
    public var badge: BadgeMetrics = .init()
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
        radii = metrics.radii.reduce(into: radii) { radii, stated in radii[stated.key] = stated.value }
        elevation.shadows.merge(metrics.shadows) { _, own in own }
    }

    public func surfaceShape(_ tier: CornerRadii.Tier) -> ConcentricRectangle { ConcentricRectangle(corners: cornerStyle(for: tier).edgeCornerStyle, isUniform: true) }

    func cornerStyle(for tier: CornerRadii.Tier) -> CornerRadii.Style { surface.isConcentric ? .concentricMinimum(radii[tier]) : .fixed(radii[tier]) }

    public func uniforms(in environment: EnvironmentValues, increasedContrastScale: Float = 1.5) -> ThemeUniforms {
        let palette = colors.resolved(in: environment)
        let contrast = environment.colorSchemeContrast
        let channel = { (role: SolvedColorScheme.Role) in palette[role].linearRGBA(.displayP3) }
        return ThemeUniforms(
            canvas: channel(.canvas), surface: channel(.surface), panel: channel(.panel), overlay: channel(.overlay), primaryInk: channel(.primary), secondaryInk: channel(.secondary),
            mutedInk: channel(.muted), border: channel(.border), borderSubtle: channel(.borderSubtle), accent: channel(.accent), selection: channel(.selected), scrim: channel(.scrim),
            shadow: channel(.shadow), cornerRadius: Float(radii.panel), hairlineWidth: Float(controls.hairlineWidth(pixelLength: environment.pixelLength, contrast: contrast)),
            contrastScale: contrast == .increased ? increasedContrastScale : 1, pixelScale: Float(environment.displayScale))
    }
}

extension Theme {
    public init(accent: SwiftUI.Color) {
        self = .system
        colors.accentSource = .fixed(AdaptiveColor(accent))
    }
}

@MemberwiseInit(.public) public struct ThemeUniforms: Hashable, Sendable, BitwiseCopyable {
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
}

@MainActor final class ChangedTheme {
    private var kept: Theme?

    func applying(_ change: (inout Theme) -> Void, to inherited: Theme) -> Theme {
        var changed = inherited
        change(&changed)
        let current = kept.flatMap { $0 == changed ? $0 : nil } ?? changed
        kept = current
        return current
    }
}

private struct ThemeChange: ViewModifier {
    @Environment(\.configuredTheme) private var inherited
    @State private var theme = ChangedTheme()

    let change: (inout Theme) -> Void

    func body(content: Content) -> some View {
        let theme = theme.applying(change, to: inherited)
        content.environment(\.configuredTheme, theme).transformEnvironment(\.controlSize) { size in size = theme.typography.controlSize(for: size) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry package var configuredTheme: Theme = .system
    @Entry public var themeAccent: AdaptiveColor?

    public var theme: Theme {
        get {
            var effective = configuredTheme
            effective.colors.systemColors = systemColors
            effective.colors.scopedAccent = themeAccent
            return effective
        }
        set {
            configuredTheme = newValue
            configuredTheme.colors.systemColors = nil
            configuredTheme.colors.scopedAccent = nil
        }
    }

    public var resolvedAppearance: ResolvedAppearance { ResolvedAppearance(environment: self) }

    public var resolvedPalette: ResolvedPalette { theme.colors.resolved(in: self) }

    public var hairlineWidth: CGFloat { configuredTheme.controls.hairlineWidth(pixelLength: pixelLength, contrast: colorSchemeContrast) }

    public var focusRingWidth: CGFloat { configuredTheme.controls.focusRingWidth(for: colorSchemeContrast) }
}

extension View { public func theme(_ change: @escaping (inout Theme) -> Void) -> some View { modifier(ThemeChange(change: change)) } }

extension SolvedColorScheme.Role: ShapeStyle { public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { environment.resolvedPalette[self].resolved } }

extension ShapeStyle where Self == SolvedColorScheme.Role { public static func theme(_ role: SolvedColorScheme.Role) -> Self { role } }
