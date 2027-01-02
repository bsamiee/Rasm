internal import AppKit
public import Color
internal import ColorUI
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ControlSymbols: Equatable, Sendable {
    public var missing: SystemSymbol? = nil
    public var copy: SystemSymbol = .init("doc.on.doc")
    public var share: SystemSymbol = .init("square.and.arrow.up")
    public var undo: SystemSymbol = .init("arrow.uturn.backward")
    public var redo: SystemSymbol = .init("arrow.uturn.forward")
    public var warning: SystemSymbol = .init("exclamationmark.triangle")
    public var alert: SystemSymbol = .init("exclamationmark.triangle.fill")
    public var mutedMicrophone: SystemSymbol = .init("microphone.slash.fill")
    public var layers: SystemSymbol = .init("square.stack.3d.up")
    public var contrast: SystemSymbol = .init("circle.lefthalf.filled")
    public var download: SystemSymbol = .init("square.and.arrow.down")
    public var commands: SystemSymbol = .init("command")
    public var shortcuts: SystemSymbol = .init("keyboard")
    public var clear: SystemSymbol = .init("xmark.circle.fill")
    public var drop: SystemSymbol = .init("tray.and.arrow.down")
    public var up: SystemSymbol = .init("chevron.up")
    public var down: SystemSymbol = .init("chevron.down")
    public var back: SystemSymbol = .init("chevron.backward")
    public var forward: SystemSymbol = .init("chevron.forward")
    public var close: SystemSymbol = .init("xmark")
    public var search: SystemSymbol = .init("magnifyingglass")
    public var filter: SystemSymbol = .init("line.3.horizontal.decrease.circle")
    public var locked: SystemSymbol = .init("lock.fill")
    public var add: SystemSymbol = .init("plus")
    public var application: SystemSymbol = .init("app")
    public var sampleColor: SystemSymbol = .init("eyedropper")
    public var selected: SystemSymbol = .init("checkmark")
    public var remove: SystemSymbol = .init("minus.circle")
    public var more: SystemSymbol = .init("ellipsis.circle")
    public var zoomIn: SystemSymbol = .init("arrow.up.left.and.arrow.down.right")
    public var zoomOut: SystemSymbol = .init("arrow.down.right.and.arrow.up.left")
    public var equalize: SystemSymbol = .init("rectangle.split.2x1")
    public var reset: SystemSymbol = .init("arrow.counterclockwise")
    public var modified: SystemSymbol = .init("circle.fill")
    public var pinned: SystemSymbol = .init("pin.fill")
    public var delete: SystemSymbol = .init("trash")
    public var follow: SystemSymbol = .init("arrow.down.to.line")
    public var distribute: SystemSymbol = .init("distribute.horizontal.center")
    public var play: SystemSymbol = .init("play.fill")
    public var pause: SystemSymbol = .init("pause.fill")
    public var reveal: SystemSymbol = .init("eye")
    public var conceal: SystemSymbol = .init("eye.slash")
    public var horizontalAdjustment: SystemSymbol = .init("arrow.left.and.right")
    public var verticalAdjustment: SystemSymbol = .init("arrow.up.and.down")
    public var checked: SystemSymbol = .init("checkmark.square.fill")
    public var unchecked: SystemSymbol = .init("square")

    public func adjustment(along axis: Axis) -> String { axis.oriented(horizontalAdjustment, verticalAdjustment).0.name }
}

@MemberwiseInit(.public) public struct Theme: Equatable, Sendable {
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
    public var symbols: ControlSymbols = .init()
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
    public var radialMenu: RadialMenuStyle = .init()
    public var keyCap: KeyCapMetrics = .init()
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

    public func surfaceShape(_ tier: CornerRadii.Tier) -> ConcentricRectangle { ConcentricRectangle(corners: cornerStyle(for: tier).edgeCornerStyle(in: self), isUniform: true) }
    func cornerStyle(for tier: CornerRadii.Tier) -> CornerRadii.Style { surface.isConcentric ? .concentricMinimum(radii[tier]) : .fixed(radii[tier]) }

    public func uniforms(in environment: EnvironmentValues, increasedContrastScale: Float = 1.5) -> ThemeUniforms {
        let palette = colors.resolved(in: environment)
        let contrast = environment.colorSchemeContrast
        return ThemeUniforms(
            palette: palette, cornerRadius: Float(radii.panel), hairlineWidth: Float(controls.hairlineWidth(pixelLength: environment.pixelLength, contrast: contrast)),
            contrastScale: contrast == .increased ? increasedContrastScale : 1, pixelScale: Float(environment.displayScale))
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
        let result = kept.flatMap { $0 == changed ? $0 : nil } ?? changed
        kept = result
        return result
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

public enum AppearanceChoice: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case system, light, dark

    public var id: Self { self }

    private var descriptor: (title: LocalizedStringResource, name: NSAppearance.Name?) {
        switch self {
        case .system: (.system, nil)
        case .light: (.light, .aqua)
        case .dark: (.dark, .darkAqua)
        }
    }

    public var title: LocalizedStringResource { descriptor.title }
    var appearance: NSAppearance? { descriptor.name.flatMap(NSAppearance.init(named:)) }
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

extension View { public func appAppearance(_ choice: AppearanceChoice) -> some View { onChange(of: choice, initial: true) { NSApplication.shared.appearance = choice.appearance } } }
