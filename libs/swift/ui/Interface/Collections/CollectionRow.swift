private import CasePathsCore
internal import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CollectionRow<Leading: View, Trailing: View>: View {
    private let title: Text
    private let subtitle: Text?
    private let icon: SymbolSource?
    private let isSelected: Bool
    private let isHighlighted: Bool
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    public init(
        _ title: Text, subtitle: Text? = nil, icon: SymbolSource? = nil, isSelected: Bool = false, isHighlighted: Bool = false, @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        (self.title, self.subtitle, self.icon) = (title, subtitle, icon)
        (self.isSelected, self.isHighlighted) = (isSelected, isHighlighted)
        (self.leading, self.trailing) = (leading(), trailing())
    }

    public var body: some View {
        let ink: (title: SolvedColorScheme.Role, subtitle: SolvedColorScheme.Role) = isEnabled ? (.primary, .secondary) : (.disabled, .disabled)
        HStack(spacing: theme.spacing.item) {
            icon.map { icon in Glyph(icon).foregroundStyle(isEnabled && isSelected ? SolvedColorScheme.Role.accent : ink.subtitle).frame(minWidth: theme.spacing.lg) }
            leading
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                title.font(theme.typography.body).foregroundStyle(ink.title).helpWhenTruncated(title)
                subtitle.map { subtitle in subtitle.font(theme.typography.caption).foregroundStyle(ink.subtitle).helpWhenTruncated(subtitle) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }.rowSurface(isSelected: isSelected, isHighlighted: isHighlighted)
    }
}

private struct RowSurface: ViewModifier {
    let isSelected: Bool
    let isHighlighted: Bool

    @Environment(\.theme) private var theme
    @Environment(\.collectionRowLineLimit) private var lineLimit
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let shape = theme.surfaceShape(.control)
        let wash: SolvedColorScheme.Role? = isSelected ? .selected : isHighlighted && isEnabled ? .hover : nil
        content.lineLimit(lineLimit).padding(.vertical, theme.spacing.xs).padding(.horizontal, theme.spacing.sm).background {
            wash.map { wash in shape.fill(theme.colors[wash]).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity) }
        }.accessibilityElement(children: .contain).selectionCue(isSelected, in: shape)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var collectionRowLineLimit: Int? = 1 }

extension View { func rowSurface(isSelected: Bool, isHighlighted: Bool) -> some View { modifier(RowSurface(isSelected: isSelected, isHighlighted: isHighlighted)) } }
