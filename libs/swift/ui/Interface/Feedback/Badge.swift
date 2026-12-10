public import Appearance
public import Foundation
internal import Interaction
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum BadgeTone: Hashable, Sendable {
    case neutral
    case accent
    case info
    case success
    case warning
    case destructive
    case custom(AdaptiveColor)

    func adaptiveColor(in palette: Palette) -> AdaptiveColor {
        switch self {
            case .neutral: palette.secondary
            case .accent: palette.accent
            case .info: palette.info
            case .success: palette.success
            case .warning: palette.warning
            case .destructive: palette.destructive
            case .custom(let color): color
        }
    }

    var differentiationSymbol: String? {
        switch self {
            case .neutral, .accent, .custom: nil
            case .info: "info.circle.fill"
            case .success: "checkmark.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .destructive: "xmark.octagon.fill"
        }
    }
}

public enum BadgeAppearance: Hashable, CaseIterable, Sendable {
    case subtle
    case filled
    case outline
    case glass
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Badge<Leading: View, Trailing: View>: View {
    private let title: Text
    private let tone: BadgeTone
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

    public init(
        _ title: Text,
        tone: BadgeTone = .neutral,
        appearance: BadgeAppearance = .subtle,
        showsStatusDot: Bool = false,
        isSelected: Bool = false,
        onRemove: (@MainActor () -> Void)? = nil,
        @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() },
    ) {
        self.title = title
        self.tone = tone
        self.appearance = appearance
        self.showsStatusDot = showsStatusDot
        self.isSelected = isSelected
        self.onRemove = onRemove
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        let baseColor = tone.adaptiveColor(in: theme.colors)
        let metrics = sizeMetrics
        let shape = Capsule()
        let foreground = resolvedForeground(baseColor: baseColor)

        HStack(spacing: metrics.spacing) {
            if showsStatusDot {
                statusMarker(color: baseColor, diameter: metrics.dotSize)
            }
            leading
            title
                .font(metrics.font)
                .lineLimit(1)
            trailing
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: metrics.iconSize, weight: .semibold))
                        .accessibilityLabel(Text("Remove \(title)", bundle: .module))
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled)
            }
        }
        .foregroundStyle(foreground)
        .opacity(isEnabled ? 1.0 : 0.45)
        .padding(.horizontal, metrics.horizontalPadding)
        .padding(.vertical, metrics.verticalPadding)
        .background { backgroundFill(baseColor: baseColor, shape: shape) }
        .hairlineBorder(borderStyle(baseColor: baseColor), in: shape, widthMultiplier: borderMultiplier)
        .modifier(BadgeGlassModifier(enabled: appearance == .glass, shape: shape))
        .selectionCue(isSelected, in: shape)
        .accessibilityElement(children: onRemove == nil ? .combine : .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var sizeMetrics: (font: Font, horizontalPadding: CGFloat, verticalPadding: CGFloat, spacing: CGFloat, dotSize: CGFloat, iconSize: CGFloat) {
        switch controlSize {
            case .mini: (theme.typography.caption2, 6, 1.5, 3, 5, 8)
            case .small: (theme.typography.caption, 7, 2, 4, 6, 9)
            case .regular: (theme.typography.footnote, 8, 3, 4, 7, 10)
            case .large, .extraLarge: (theme.typography.callout, 10, 4, 6, 8, 11)
            @unknown default: (theme.typography.footnote, 8, 3, 4, 7, 10)
        }
    }

    private func resolvedForeground(baseColor: AdaptiveColor) -> AnyShapeStyle {
        switch appearance {
            case .filled:
                AnyShapeStyle(theme.colors.foreground(theme.colors.primary, on: baseColor))
            case .subtle, .outline, .glass:
                AnyShapeStyle(tone == .neutral ? theme.colors.primary : baseColor)
        }
    }

    @ViewBuilder
    private func backgroundFill(baseColor: AdaptiveColor, shape: Capsule) -> some View {
        switch appearance {
            case .filled:
                shape.fill(baseColor)
            case .subtle:
                shape.fill(subtleWash)
            case .outline, .glass:
                Color.clear
        }
    }

    private var subtleWash: AdaptiveColor {
        switch (isSelected, tone) {
            case (true, _):
                theme.colors[.selected]
            case (false, .destructive):
                theme.colors[.dangerSurface]
            case (false, .accent):
                theme.colors[.highlight]
            case (false, .neutral), (false, .info), (false, .success), (false, .warning), (false, .custom):
                theme.colors[.disabledSurface]
        }
    }

    private func borderStyle(baseColor: AdaptiveColor) -> AdaptiveColor {
        switch (appearance, isSelected) {
            case (_, true): theme.colors.accent
            case (.outline, false): baseColor
            case (.subtle, false), (.filled, false), (.glass, false): theme.colors.borderSubtle
        }
    }

    private var borderMultiplier: CGFloat {
        switch (appearance, differentiateWithoutColor) {
            case (.outline, _): 1.25
            case (.subtle, true): 1.0
            case (.subtle, false), (.filled, _), (.glass, _): 0.0
        }
    }

    @ViewBuilder
    private func statusMarker(color: AdaptiveColor, diameter: CGFloat) -> some View {
        if differentiateWithoutColor, let symbol = tone.differentiationSymbol {
            Image(systemName: symbol)
                .font(.system(size: diameter + 3))
                .foregroundStyle(color)
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(color)
                .frame(width: diameter, height: diameter)
                .accessibilityHidden(true)
        }
    }
}

private struct BadgeGlassModifier: ViewModifier {
    let enabled: Bool
    let shape: Capsule

    func body(content: Content) -> some View {
        if enabled {
            content.surface(.control(isInteractive: false), in: shape)
        } else {
            content
        }
    }
}

extension Badge where Leading == EmptyView, Trailing == EmptyView {
    public init(
        _ title: LocalizedStringResource,
        tone: BadgeTone = .neutral,
        appearance: BadgeAppearance = .subtle,
        showsStatusDot: Bool = false,
        isSelected: Bool = false,
        onRemove: (@MainActor () -> Void)? = nil,
    ) {
        self.init(
            Text(title),
            tone: tone,
            appearance: appearance,
            showsStatusDot: showsStatusDot,
            isSelected: isSelected,
            onRemove: onRemove,
        )
    }

    public init(
        count: Int,
        maximum: Int = 99,
        tone: BadgeTone = .accent,
        appearance: BadgeAppearance = .filled,
    ) {
        let clamped = max(0, count)
        let cap = max(1, maximum)
        let label: Text =
            clamped > cap
            ? Text("\(cap.formatted(.number))+", bundle: .module)
            : Text(clamped, format: .number)
        self.init(label.monospacedDigit(), tone: tone, appearance: appearance)
    }
}
