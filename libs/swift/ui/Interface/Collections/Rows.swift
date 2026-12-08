public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CollectionRow<Leading: View, Accessory: View>: View {
    private let title: Text
    private let detail: Text?
    private let leading: Leading
    private let accessory: Accessory

    @Environment(\.interfaceTheme) private var theme

    public init(
        _ title: Text,
        detail: Text? = nil,
        @ViewBuilder leading: () -> Leading = { EmptyView() },
        @ViewBuilder accessory: () -> Accessory = { EmptyView() },
    ) {
        self.title = title
        self.detail = detail
        self.leading = leading()
        self.accessory = accessory()
    }

    public var body: some View {
        HStack(spacing: theme.metrics.itemSpacing) {
            leading
            VStack(alignment: .leading, spacing: 2) {
                title
                detail?.font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            accessory
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

public struct MetadataRows<Data: RandomAccessCollection, Value: View>: View where Data.Element: Identifiable {
    private let data: Data
    private let label: (Data.Element) -> Text
    private let value: (Data.Element) -> Value

    @Environment(\.interfaceTheme) private var theme
    @Namespace private var labels

    public init(
        _ rows: Data,
        label: @escaping (Data.Element) -> Text,
        @ViewBuilder value: @escaping (Data.Element) -> Value,
    ) {
        data = rows
        self.label = label
        self.value = value
    }

    public var body: some View {
        Grid(alignment: .leading, horizontalSpacing: theme.metrics.itemSpacing) {
            ForEach(data) { item in
                GridRow(alignment: .firstTextBaseline) {
                    label(item)
                        .foregroundStyle(theme.colors.secondary)
                        .gridColumnAlignment(.trailing)
                        .accessibilityLabeledPair(role: .label, id: item.id, in: labels)
                    value(item)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabeledPair(role: .content, id: item.id, in: labels)
                }
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct CollectionRowHighlight: ViewModifier {
    let isSelected: Bool

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.self) private var environment
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    func body(content: Content) -> some View {
        let theme = environment.interfaceTheme
        let colors = theme.colors
        let shape = RoundedRectangle(cornerRadius: theme.metrics.cornerRadius ?? 6)
        let background: Color =
            switch (enabled, isSelected, appearsActive, focused, hovered) {
                case (true, true, true, _, _): colors.selection
                case (true, true, false, _, _): colors.secondary.opacity(0.18)
                case (true, false, true, false, true): colors.primary.opacity(0.06)
                default: .clear
            }
        let fill = background.resolve(in: environment)
        let foreground: AnyShapeStyle =
            switch (enabled, fill.opacity >= 1) {
                case (false, _): AnyShapeStyle(colors[.disabled])
                case (true, true): AnyShapeStyle(colors.foreground(colors.primary, onOpaque: fill, in: environment))
                case (true, false): AnyShapeStyle(.foreground)
            }
        return
            content
            .foregroundStyle(foreground)
            .background(fill, in: shape)
            .onAdmittedHover { hovered = $0 }
            .selectionCue(isSelected, in: shape)
    }
}

extension View {
    public func collectionRowHighlight(isSelected: Bool) -> some View {
        modifier(CollectionRowHighlight(isSelected: isSelected))
    }
}
