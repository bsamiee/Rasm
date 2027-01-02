public import Color
public import CoreFoundation
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SymbolToggleMetrics: Hashable, Sendable {
    public var corners: CornerRadii.Tier = .capsule
    public var diameter: CGFloat = 26
    public var symbolSize: CGFloat = 13
    public var diameterAboveTitle: CGFloat = 38
    public var symbolSizeAboveTitle: CGFloat = 17
    public var spacing: CGFloat? = nil
    public var offOpacity: Double = 0.5
    public var symbol: StateValue<SystemSymbol>? = nil
    public var mixedSymbol: SystemSymbol = .init("minus.square.fill")
    public var mixedIndicator: SystemSymbol = .init("minus")
    public var ink: StateValue<SolvedColorScheme.Role> = StateValue(.secondary, [.mixed: .accent, .selected: .accent])
    public var iconFill: SolvedColorScheme.Role = .selected
    public var surface: StateValue<SurfaceStyle.Tier?> = StateValue(.control(), [.mixed: .wash(.selected), .selected: .wash(.selected)])
}

@MemberwiseInit(.public) public struct SymbolToggleStyle: ToggleStyle {
    public enum TitlePlacement: Hashable, Sendable {
        case beside
        case below
        case hidden
    }

    @Init(.public, default: TitlePlacement.beside) private let title: TitlePlacement
    @Init(.public, default: nil) private let tint: AdaptiveColor?
    @Init(.public, default: true) private let fillsCircle: Bool

    @Init(.ignore) @Environment(\.configuredTheme.symbolToggle.corners) private var corners

    public func makeBody(configuration: Configuration) -> some View {
        ToggleButton(configuration: configuration, tier: title == .hidden ? corners : .control) { _, _, _ in
            configuration.label.labelStyle(.symbol(configuration.selection, title: title, tint: tint, fillsCircle: fillsCircle))
        }
    }
}

public struct SymbolLabelStyle: LabelStyle {
    fileprivate let selection: SelectionState
    fileprivate let title: SymbolToggleStyle.TitlePlacement
    fileprivate let tint: AdaptiveColor?
    fileprivate let fillsCircle: Bool

    @Environment(\.theme) private var theme

    public func makeBody(configuration: Configuration) -> some View {
        let metrics = theme.symbolToggle
        let spacing = metrics.spacing ?? theme.spacing.sm
        let (diameter, size) = title == .below ? (metrics.diameterAboveTitle, metrics.symbolSizeAboveTitle) : (metrics.diameter, metrics.symbolSize)
        let icon = symbol(configuration, diameter: diameter, size: size)
        switch title {
        case .beside:
            HStack(spacing: spacing) {
                icon
                configuration.title.frame(maxWidth: .infinity, alignment: .leading)
            }.contentShape(.rect)
        case .below:
            VStack(spacing: spacing) {
                icon
                configuration.title
            }.contentShape(.rect)
        case .hidden: icon.accessibilityLabel { _ in configuration.title }
        }
    }

    private func symbol(_ configuration: Configuration, diameter: CGFloat, size: CGFloat) -> some View {
        let shape = theme.surfaceShape(theme.symbolToggle.corners)
        let isOn = selection != .unselected
        let fill = tint ?? theme.colors[theme.symbolToggle.ink[ControlState(selection: selection)]]
        let style: (ink: AnyShapeStyle, background: AnyShapeStyle?, saturation: Double, opacity: Double) =
            switch (isOn, fillsCircle) {
            case (true, true): (AnyShapeStyle(theme.colors.foreground(theme.colors.primary, on: fill, requirement: .ui)), AnyShapeStyle(fill), 1, 1)
            case (true, false): (AnyShapeStyle(tint ?? theme.colors.primary), nil, 1, 1)
            case (false, true): (AnyShapeStyle(theme.colors.primary), AnyShapeStyle(.theme(.disabledSurface)), 1, 1)
            case (false, false): (AnyShapeStyle(theme.colors.primary), nil, 0, theme.symbolToggle.offOpacity)
            }
        return configuration.icon.font(.system(size: size)).frame(width: diameter, height: diameter).foregroundStyle(style.ink).background { style.background.map { shape.fill($0) } }.saturation(
            style.saturation
        ).opacity(style.opacity).selectionCue(isOn, in: shape)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LabelStyle where Self == SymbolLabelStyle {
    public static func symbol(_ selection: SelectionState, title: SymbolToggleStyle.TitlePlacement = .beside, tint: AdaptiveColor? = nil, fillsCircle: Bool = true) -> Self {
        SymbolLabelStyle(selection: selection, title: title, tint: tint, fillsCircle: fillsCircle)
    }
}

extension ToggleStyle where Self == SymbolToggleStyle {
    public static func symbol(title: SymbolToggleStyle.TitlePlacement = .beside, tint: AdaptiveColor? = nil, fillsCircle: Bool = true) -> Self {
        SymbolToggleStyle(title: title, tint: tint, fillsCircle: fillsCircle)
    }
}
