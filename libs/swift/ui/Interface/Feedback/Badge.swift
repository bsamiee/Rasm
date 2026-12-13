internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum BadgeAppearance: Hashable, CaseIterable, Sendable {
    case subtle
    case filled
    case outline
    case glass
}

extension Palette.Role {
    var status: (symbol: String?, wash: Palette.InteractionWash) {
        switch self {
        case .accent: (nil, .highlight)
        case .info: ("info.circle.fill", .disabledSurface)
        case .success: ("checkmark.circle.fill", .disabledSurface)
        case .warning: ("exclamationmark.triangle.fill", .disabledSurface)
        case .destructive: ("xmark.octagon.fill", .dangerSurface)
        case .canvas, .surface, .panel, .raisedSurface, .overlay, .primary, .secondary, .muted, .disabled, .border, .borderSubtle, .selection, .scrim, .shadow: (nil, .disabledSurface)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct BadgeMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var horizontalInset: CGFloat?
    public var verticalInset: CGFloat?
    public var miniVerticalScale: CGFloat
    public var statusDotCapHeightScale: CGFloat
    public var borderWidthMultiplier: CGFloat

    public init(horizontalInset: CGFloat? = nil, verticalInset: CGFloat? = nil, miniVerticalScale: CGFloat = 0.5, statusDotCapHeightScale: CGFloat = 0.5, borderWidthMultiplier: CGFloat = 1) {
        self.horizontalInset = horizontalInset.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.verticalInset = verticalInset.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.miniVerticalScale = miniVerticalScale.isFinite && miniVerticalScale > 0 ? miniVerticalScale : 0.5
        self.statusDotCapHeightScale = statusDotCapHeightScale.isFinite && statusDotCapHeightScale > 0 ? statusDotCapHeightScale : 0.5
        self.borderWidthMultiplier = borderWidthMultiplier.isFinite && borderWidthMultiplier >= 0 ? borderWidthMultiplier : 1
    }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var badgeMetrics: BadgeMetrics = .standard }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Badge<Leading: View, Trailing: View>: View {
    private let title: Text
    private let accessibilityTitle: Text?
    private let accessibilityStatus: Text?
    private let tone: Palette.Role
    private let tint: AdaptiveColor?
    private let appearance: BadgeAppearance
    private let showsStatusDot: Bool
    private let isSelected: Bool
    private let onRemove: (@MainActor () -> Void)?
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.badgeMetrics) private var badgeMetrics
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.controlSize) private var controlSize
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.isEnabled) private var isEnabled

    public var body: some View {
        let shape = Capsule()
        let (colors, fonts, spacing) = (theme.colors, theme.typography, theme.spacing)
        let color = tint ?? colors[tone]
        let preferred = tint ?? colors[tone == .secondary ? .primary : tone]
        let (symbol, wash) = tone.status
        let hasAccessories = Leading.self != EmptyView.self || Trailing.self != EmptyView.self || onRemove != nil
        let metrics = badgeMetrics.resolvedInsets(for: controlSize, spacing: spacing)
        let font = fonts.font(for: metrics.role)
        let mark = max(pixelLength, VerticalTextMetrics.snappedToPixel(fonts.opticalCapHeight(for: metrics.role, in: fontContext) * badgeMetrics.statusDotCapHeightScale, pixelLength: pixelLength))
        let style: (fill: AdaptiveColor?, glass: SurfaceTier?, ink: AdaptiveColor, border: AdaptiveColor, drawsBorder: Bool) =
            switch appearance {
            case .subtle: (colors[isSelected ? .selected : wash], nil, preferred, colors.borderSubtle, differentiateWithoutColor)
            case .filled: (color, nil, colors.primary, colors.borderSubtle, false)
            case .outline: (nil, nil, preferred, color, true)
            case .glass: (nil, .control(interactivity: .passive), preferred, colors.borderSubtle, false)
            }
        let backdrop = style.fill ?? colors.surface
        let ink = colors.foreground(isEnabled ? style.ink : colors.disabled, on: backdrop)
        let markInk = colors.foreground(isEnabled ? color : colors.disabled, on: backdrop, requirement: .ui)
        let label = accessibilityTitle ?? title
        let removeLabel = Text("Remove \(label)", bundle: .module)

        HStack(spacing: spacing.xs) {
            switch (showsStatusDot, differentiateWithoutColor ? symbol : nil) {
            case (_, let symbol?): Image(systemName: symbol).font(font).foregroundStyle(markInk).accessibilityHidden(true)
            case (true, nil): Circle().fill(markInk).frame(width: mark, height: mark).accessibilityHidden(true)
            case (false, nil): EmptyView()
            }
            leading
            title.font(font).lineLimit(1).accessibilityLabel(label).accessibilityValue(accessibilityStatus ?? Text(verbatim: ""), isEnabled: accessibilityStatus != nil).accessibilityAddTraits(
                isSelected ? .isSelected : [])
            trailing
            onRemove.map { remove in
                Button(action: remove) { ActionIconLabel(systemImage: "xmark", title: removeLabel).font(font.weight(.semibold)).imageScale(.small) }.buttonStyle(.borderless).help(removeLabel)
            }
        }.foregroundStyle(ink).padding(.horizontal, metrics.horizontal).padding(.vertical, metrics.vertical).background {
            style.fill.map { fill in shape.fill(fill) }
            style.glass.map { tier in SwiftUI.Color.clear.surface(tier, in: shape) }
        }.hairlineBorder(isSelected ? colors.accent : style.border, in: shape, widthMultiplier: isSelected || style.drawsBorder ? badgeMetrics.borderWidthMultiplier : 0).accessibilityElement(
            children: hasAccessories ? .contain : .combine
        ).selectionCue(isSelected, in: shape)
    }
}

extension Badge {
    public init(
        _ title: Text, tone: Palette.Role = .secondary, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .subtle, showsStatusDot: Bool = false, isSelected: Bool = false,
        accessibilityStatus: Text? = nil, onRemove: (@MainActor () -> Void)? = nil, @ContentBuilder leading: () -> Leading = { EmptyView() }, @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.init(
            title: title, accessibilityTitle: nil, accessibilityStatus: accessibilityStatus, tone: tone, tint: tint, appearance: appearance, showsStatusDot: showsStatusDot, isSelected: isSelected,
            onRemove: onRemove, leading: leading(), trailing: trailing())
    }
}

extension Badge where Leading == EmptyView, Trailing == EmptyView {
    public init(
        _ title: LocalizedStringResource, tone: Palette.Role = .secondary, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .subtle, showsStatusDot: Bool = false, isSelected: Bool = false,
        accessibilityStatus: LocalizedStringResource? = nil, onRemove: (@MainActor () -> Void)? = nil
    ) {
        self.init(
            Text(title), tone: tone, tint: tint, appearance: appearance, showsStatusDot: showsStatusDot, isSelected: isSelected, accessibilityStatus: accessibilityStatus.map { Text($0) },
            onRemove: onRemove)
    }

    public init(count: Int, maximum: Int = 99, tone: Palette.Role = .accent, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .filled) {
        let (shown, cap) = (max(0, count), max(1, maximum))
        let full = Text(shown, format: .number)
        let label = shown > cap ? Text("\(Text(cap, format: .number))+", bundle: .module) : full
        self.init(
            title: label.monospacedDigit(), accessibilityTitle: full, accessibilityStatus: nil, tone: tone, tint: tint, appearance: appearance, showsStatusDot: false, isSelected: false, onRemove: nil,
            leading: EmptyView(), trailing: EmptyView())
    }
}
