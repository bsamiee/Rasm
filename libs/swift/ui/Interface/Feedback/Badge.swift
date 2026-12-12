public import Appearance
public import Foundation
internal import Interaction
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

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Badge<Leading: View, Trailing: View>: View {
    private let title: Text
    private let tone: Palette.Role
    private let tint: AdaptiveColor?
    private let appearance: BadgeAppearance
    private let showsStatusDot: Bool
    private let isSelected: Bool
    private let onRemove: (@MainActor () -> Void)?
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.isEnabled) private var isEnabled

    public var body: some View {
        let shape = Capsule()
        let (colors, fonts) = (theme.colors, theme.typography)
        let color = tint ?? colors[tone]
        let ink = tint ?? colors[tone == .secondary ? .primary : tone]
        let (symbol, wash) = tone.status
        let metrics: (font: Font, horizontal: CGFloat, vertical: CGFloat, spacing: CGFloat, mark: CGFloat) =
            switch controlSize {
            case .mini: (fonts.caption2, 6, 1.5, 3, 5)
            case .small: (fonts.caption, 7, 2, 4, 6)
            case .large, .extraLarge: (fonts.callout, 10, 4, 6, 8)
            case .regular, _: (fonts.footnote, 8, 3, 4, 7)
            }
        let style: (fill: AdaptiveColor?, glass: SurfaceTier?, ink: SwiftUI.Color, border: AdaptiveColor, width: CGFloat) =
            switch appearance {
            case .subtle: (colors[isSelected ? .selected : wash], nil, ink.swiftUIColor, colors.borderSubtle, differentiateWithoutColor ? 1 : 0)
            case .filled: (color, nil, SwiftUI.Color(colors.foreground(colors.primary, on: color)), colors.borderSubtle, 0)
            case .outline: (nil, nil, ink.swiftUIColor, color, 1.25)
            case .glass: (nil, .control(interactivity: .passive), ink.swiftUIColor, colors.borderSubtle, 0)
            }

        HStack(spacing: metrics.spacing) {
            switch (showsStatusDot, differentiateWithoutColor ? symbol : nil) {
            case (true, let symbol?): Image(systemName: symbol).font(.system(size: metrics.mark + 3)).foregroundStyle(color).accessibilityHidden(true)
            case (true, nil): Circle().fill(color).frame(width: metrics.mark, height: metrics.mark).accessibilityHidden(true)
            case (false, _): EmptyView()
            }
            leading
            title.font(metrics.font).lineLimit(1)
            trailing
            onRemove.map { remove in
                Button(action: remove) { Image(systemName: "xmark").font(.system(size: metrics.mark + 3, weight: .semibold)).accessibilityLabel(Text("Remove \(title)", bundle: .module)) }.buttonStyle(
                    .plain)
            }
        }.foregroundStyle(style.ink).opacity(isEnabled ? 1 : 0.45).padding(.horizontal, metrics.horizontal).padding(.vertical, metrics.vertical).background {
            style.fill.map { fill in shape.fill(fill) }
            style.glass.map { tier in SwiftUI.Color.clear.surface(tier, in: shape) }
        }.hairlineBorder(isSelected ? colors.accent : style.border, in: shape, widthMultiplier: isSelected ? 1.25 : style.width).accessibilityElement(children: onRemove == nil ? .combine : .contain)
            .selectionCue(isSelected, in: shape)
    }
}

extension Badge {
    public init(
        _ title: Text, tone: Palette.Role = .secondary, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .subtle, showsStatusDot: Bool = false, isSelected: Bool = false,
        onRemove: (@MainActor () -> Void)? = nil, @ContentBuilder leading: () -> Leading = { EmptyView() }, @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) { self.init(title: title, tone: tone, tint: tint, appearance: appearance, showsStatusDot: showsStatusDot, isSelected: isSelected, onRemove: onRemove, leading: leading(), trailing: trailing()) }
}

extension Badge where Leading == EmptyView, Trailing == EmptyView {
    public init(
        _ title: LocalizedStringResource, tone: Palette.Role = .secondary, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .subtle, showsStatusDot: Bool = false, isSelected: Bool = false,
        onRemove: (@MainActor () -> Void)? = nil
    ) { self.init(Text(title), tone: tone, tint: tint, appearance: appearance, showsStatusDot: showsStatusDot, isSelected: isSelected, onRemove: onRemove) }

    public init(count: Int, maximum: Int = 99, tone: Palette.Role = .accent, tint: AdaptiveColor? = nil, appearance: BadgeAppearance = .filled) {
        let (shown, cap) = (max(0, count), max(1, maximum))
        let label = shown > cap ? Text("\(cap.formatted(.number))+", bundle: .module) : Text(shown, format: .number)
        self.init(label.monospacedDigit(), tone: tone, tint: tint, appearance: appearance)
    }
}
