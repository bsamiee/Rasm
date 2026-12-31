public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum BadgeAppearance: Hashable, CaseIterable, Sendable {
    case subtle
    case filled
    case outline
    case glass
}

@MemberwiseInit(.public) public struct BadgeMetrics: Hashable, Sendable {
    public var horizontalInset: CGFloat? = nil
    public var verticalInset: CGFloat? = nil
    public var miniVerticalScale: CGFloat = 0.5
    public var statusDotCapHeightScale: CGFloat = 0.5
    public var borderWidthMultiplier: CGFloat = 1
    public var corners: CornerRadii.Tier = .pill
    public var removalSymbol: String = "xmark"
    public var glassSurface: SurfaceStyle.Tier? = .control(isInteractive: false)

    func resolvedInsets(for controlSize: ControlSize, spacing: SpacingScale) -> (role: Typography.Role, horizontal: CGFloat, vertical: CGFloat) {
        let defaults: (role: Typography.Role, horizontal: CGFloat, vertical: CGFloat) =
            switch controlSize {
            case .mini: (.caption2, spacing.sm, spacing.xxs * miniVerticalScale)
            case .small: (.caption, spacing.sm, spacing.xxs)
            case .large, .extraLarge: (.callout, spacing.md, spacing.xs)
            case .regular, _: (.footnote, spacing.sm, spacing.xxs)
            }
        return (defaults.role, horizontalInset ?? defaults.horizontal, verticalInset ?? defaults.vertical)
    }
}

public struct Badge<Leading: View, Trailing: View>: View {
    private let title: Text
    private let accessibilityTitle: Text?
    private let accessibilityStatus: Text?
    private let tone: SolvedColorScheme.Role
    private let tint: AdaptiveColor?
    private let appearance: BadgeAppearance
    private let showsStatusDot: Bool
    private let isSelected: Bool
    private let onRemove: (@MainActor () -> Void)?
    private let leading: Leading
    private let trailing: Trailing
    @Environment(\.configuredTheme.badge.removalSymbol) private var removalSymbol

    public var body: some View {
        let hasAccessories = Leading.self != EmptyView.self || Trailing.self != EmptyView.self || onRemove != nil
        let label = accessibilityTitle ?? title
        let removeLabel = Text("Remove \(label)", bundle: .module)

        BadgeSurface(tone: tone, tint: tint, appearance: appearance, showsStatusDot: showsStatusDot, isSelected: isSelected) {
            leading
            title.accessibilityLabel(label).accessibilityValue(accessibilityStatus ?? Text(verbatim: ""), isEnabled: accessibilityStatus != nil).accessibilityAddTraits(isSelected ? .isSelected : [])
            trailing
            onRemove.map { remove in IconButton(removeLabel, systemImage: removalSymbol, action: remove).fontWeight(.semibold).imageScale(.small) }
        }.accessibilityElement(children: hasAccessories ? .contain : .combine)
    }
}

extension Badge {
    public init(
        _ title: Text, tone: SolvedColorScheme.Role = .secondary, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .subtle, showsStatusDot: Bool = false, isSelected: Bool = false,
        accessibilityStatus: Text? = nil, onRemove: (@MainActor () -> Void)? = nil, @ContentBuilder leading: () -> Leading = { EmptyView() }, @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.init(
            title: title, accessibilityTitle: nil, accessibilityStatus: accessibilityStatus, tone: tone, tint: tint, appearance: appearance, showsStatusDot: showsStatusDot, isSelected: isSelected,
            onRemove: onRemove, leading: leading(), trailing: trailing())
    }
}

extension Badge where Leading == EmptyView, Trailing == EmptyView {
    public init(
        _ title: LocalizedStringResource, tone: SolvedColorScheme.Role = .secondary, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .subtle, showsStatusDot: Bool = false,
        isSelected: Bool = false, accessibilityStatus: LocalizedStringResource? = nil, onRemove: (@MainActor () -> Void)? = nil
    ) {
        self.init(
            Text(title), tone: tone, tint: tint, appearance: appearance, showsStatusDot: showsStatusDot, isSelected: isSelected, accessibilityStatus: accessibilityStatus.map { Text($0) },
            onRemove: onRemove)
    }

    public init(count: Int, maximum: Int = 99, tone: SolvedColorScheme.Role = .accent, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .filled) {
        let (shown, cap) = (max(0, count), max(1, maximum))
        let full = Text(shown, format: .number)
        let label = shown > cap ? Text("\(Text(cap, format: .number))+", bundle: .module) : full
        self.init(
            title: label.monospacedDigit(), accessibilityTitle: full, accessibilityStatus: nil, tone: tone, tint: tint, appearance: appearance, showsStatusDot: false, isSelected: false, onRemove: nil,
            leading: EmptyView(), trailing: EmptyView())
    }
}

public struct BadgeToggleStyle: ToggleStyle {
    fileprivate let tone: SolvedColorScheme.Role
    fileprivate let tint: AdaptiveColor?
    fileprivate let appearance: BadgeAppearance

    public func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            BadgeSurface(tone: tone, tint: tint, appearance: appearance, isSelected: configuration.isOn || configuration.isMixed) { configuration.label }
        }.buttonStyle(.plain).accessibilityRepresentation { Toggle(configuration).toggleStyle(.automatic) }
    }
}

private struct BadgeSurface<Content: View>: View {
    let tone: SolvedColorScheme.Role
    let tint: AdaptiveColor?
    let appearance: BadgeAppearance
    var showsStatusDot = false
    let isSelected: Bool
    @ContentBuilder let content: () -> Content

    @Environment(\.theme) private var theme
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.controlSize) private var controlSize
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let (colors, fonts, spacing, badgeMetrics) = (theme.colors, theme.typography, theme.spacing, theme.badge)
        let shape = theme.surfaceShape(badgeMetrics.corners)
        let color = tint ?? colors[tone]
        let preferred = tint ?? colors[tone == .secondary ? .primary : tone]
        let (symbol, wash, _) = tone.status
        let metrics = badgeMetrics.resolvedInsets(for: controlSize, spacing: spacing)
        let mark = max(pixelLength, (fonts.opticalCapHeight(for: metrics.role, in: fontContext) * badgeMetrics.statusDotCapHeightScale).rounded(toPixel: pixelLength))
        let style: (fill: AdaptiveColor?, glass: SurfaceStyle.Tier?, ink: AdaptiveColor, border: AdaptiveColor, drawsBorder: Bool) =
            switch appearance {
            case .subtle: (colors[isSelected ? .selected : wash], nil, preferred, colors.borderSubtle, differentiateWithoutColor)
            case .filled: (color, nil, colors.primary, colors.borderSubtle, false)
            case .outline: (nil, nil, preferred, color, true)
            case .glass: (nil, badgeMetrics.glassSurface, preferred, colors.borderSubtle, false)
            }
        let (textColor, markColor) = isEnabled ? (style.ink, color) : (colors.disabled, colors.disabled)
        let markInk = colors.foreground(markColor, on: style.fill, requirement: .ui)

        HStack(spacing: spacing.xs) {
            switch (showsStatusDot, differentiateWithoutColor ? symbol : nil) {
            case (_, let symbol?): Image(systemName: symbol).foregroundStyle(markInk).accessibilityHidden(true)
            case (true, nil): Circle().fill(markInk).frame(width: mark, height: mark).accessibilityHidden(true)
            case (false, nil): EmptyView()
            }
            content()
        }.font(fonts.font(for: metrics.role)).lineLimit(1).foregroundStyle(colors.foreground(textColor, on: style.fill)).padding(.horizontal, metrics.horizontal).padding(.vertical, metrics.vertical)
            .background {
                style.fill.map { fill in shape.fill(fill) }
                style.glass.map { tier in SwiftUI.Color.clear.surface(tier, in: shape) }
            }.hairlineBorder(isSelected ? colors.accent : style.border, in: shape, widthMultiplier: isSelected || style.drawsBorder ? badgeMetrics.borderWidthMultiplier : 0).selectionCue(
                isSelected, in: shape)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SolvedColorScheme.Role {
    var status: (symbol: String?, wash: Self, label: LocalizedStringResource?) {
        switch self {
        case .accent: (nil, .highlight, nil)
        case .info: ("info.circle.fill", .disabledSurface, .information)
        case .success: ("checkmark.circle.fill", .disabledSurface, .success)
        case .warning: ("exclamationmark.triangle.fill", .disabledSurface, .warning)
        case .destructive: ("xmark.octagon.fill", .destructiveSurface, .error)
        default: (nil, .disabledSurface, nil)
        }
    }
}

extension ToggleStyle where Self == BadgeToggleStyle {
    public static func badge(_ appearance: BadgeAppearance = .subtle, tone: SolvedColorScheme.Role = .accent, tint: AdaptiveColor? = nil) -> Self {
        Self(tone: tone, tint: tint, appearance: appearance)
    }
}
