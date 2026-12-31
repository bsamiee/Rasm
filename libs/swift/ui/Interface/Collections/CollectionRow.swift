internal import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CollectionRow<Leading: View, Trailing: View>: View {
    private let title: Text
    private let subtitle: Text?
    private let isSelected: Bool
    private let isHighlighted: Bool
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    public init(
        _ title: Text, subtitle: Text? = nil, isSelected: Bool = false, isHighlighted: Bool = false, @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.isHighlighted = isHighlighted
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        let ink: (title: SolvedColorScheme.Role, subtitle: SolvedColorScheme.Role) = isEnabled ? (.primary, .secondary) : (.disabled, .disabled)
        HStack(spacing: theme.spacing.item) {
            leading
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                title.font(theme.typography.body).foregroundStyle(ink.title).lineLimit(1).helpWhenTruncated(title)
                subtitle.map { subtitle in subtitle.font(theme.typography.caption).foregroundStyle(ink.subtitle).lineLimit(1).helpWhenTruncated(subtitle) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }.rowSurface(isSelected: isSelected, isHighlighted: isHighlighted)
    }
}

private struct RowSurface: ViewModifier {
    let isSelected: Bool
    let isHighlighted: Bool

    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let shape = theme.surfaceShape(.control)
        let wash: SolvedColorScheme.Role? = isSelected ? .selected : isHighlighted && isEnabled ? .hover : nil
        content.padding(.vertical, theme.spacing.xs).padding(.horizontal, theme.spacing.sm).background {
            wash.map { wash in shape.fill(theme.colors[wash]).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity) }
        }.selectionCue(isSelected, in: shape).accessibilityElement(children: .contain)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { func rowSurface(isSelected: Bool, isHighlighted: Bool) -> some View { modifier(RowSurface(isSelected: isSelected, isHighlighted: isHighlighted)) } }
