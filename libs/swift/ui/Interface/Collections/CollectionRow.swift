internal import Algorithms
internal import AppKit
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct CollectionRowInteraction {
    let isSelectable: Bool
    let hasNativeSelection: Bool
    let rovesFocus: Bool
    let activate: (@MainActor (NSEvent?) -> Void)?
    var hover: (suppress: Bool, perform: @MainActor (HoverPhase) -> Void)?
}

extension EnvironmentValues { @Entry var collectionRowInteraction: CollectionRowInteraction? }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func collectionRowAction() -> some View { modifier(CollectionRowAction()) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct CollectionRowAction: ViewModifier {
    @Environment(\.collectionRowInteraction) private var interaction
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    @ViewBuilder func body(content: Content) -> some View {
        let label = content.environment(\.collectionRowInteraction, nil)
        switch (interaction, interaction?.activate) {
        case (let interaction?, let activate?):
            let button = Button {
                let click = NSApplication.shared.currentEvent.flatMap { event in event.type == .leftMouseUp || event.type == .leftMouseDown ? event : nil }
                activate(click)
            } label: {
                label.contentShape(.rect)
            }.buttonStyle(.plain).focusable(!interaction.rovesFocus, interactions: .activate).focused($isFocused).focusEffectDisabled().focusVisibleRing(
                isFocused: !interaction.rovesFocus && isFocused
            ).accessibilityAction(.default) { (isEnabled ? activate : nil)?(nil) }.allowsWindowActivationEvents()
            switch interaction.hover {
            case let hover?: button.onRestFilteredHover(suppress: hover.suppress, perform: hover.perform)
            case nil: button
            }
        default: label
        }
    }
}

public struct SelectableForEach<Data: RandomAccessCollection, SelectionID: Hashable & Sendable, Row: View>: View where Data.Element: Identifiable, Data.Element.ID: Sendable {
    private let data: Data
    private let selection: Binding<Set<SelectionID>>
    private let selectionKey: KeyPath<Data.Element, SelectionID>
    private let isSelectable: ((Data.Element) -> Bool)?
    private let row: (Data.Index, Data.Element, Bool) -> Row

    @Environment(\.isEnabled) private var isEnabled

    public init(
        _ data: Data, selection: Binding<Set<SelectionID>>, selectionKey: KeyPath<Data.Element, SelectionID>, isSelectable: ((Data.Element) -> Bool)? = nil,
        @ContentBuilder row: @escaping (Data.Index, Data.Element, _ isSelected: Bool) -> Row
    ) {
        self.data = data
        self.selection = selection
        self.selectionKey = selectionKey
        self.isSelectable = isSelectable
        self.row = row
    }

    public var body: some View {
        let selected = selection.wrappedValue
        return ForEach(data.indexed(), id: \.element.id) { index, element in
            let key = element[keyPath: selectionKey]
            let eligible = isSelectable?(element) ?? true
            let isSelected = eligible && selected.contains(key)
            let toggle: @MainActor (NSEvent?) -> Void = { _ in selection.wrappedValue = selection.wrappedValue.symmetricDifference(CollectionOfOne(key)) }
            row(index, element, isSelected).environment(
                \.collectionRowInteraction, CollectionRowInteraction(isSelectable: eligible, hasNativeSelection: false, rovesFocus: false, activate: isEnabled && eligible ? toggle : nil)
            ).accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}

public struct CollectionRow<Leading: View, Trailing: View, Accessory: View>: View {
    private let title: Text
    private let subtitle: Text?
    private let isSelected: Bool
    private let isHighlighted: Bool
    private let leading: Leading
    private let trailing: Trailing
    private let accessory: Accessory

    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.collectionRowInteraction) private var interaction

    public init(
        _ title: Text, subtitle: Text? = nil, isSelected: Bool = false, isHighlighted: Bool = false, @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() }, @ContentBuilder accessory: () -> Accessory = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.isHighlighted = isHighlighted
        self.leading = leading()
        self.trailing = trailing()
        self.accessory = accessory()
    }

    public var body: some View {
        let shape = theme.surfaceShape(.control)
        let enabled = environmentEnabled && (interaction?.isSelectable ?? true)
        let wash: Palette.InteractionWash? =
            switch (interaction?.hasNativeSelection == true, isSelected, isHighlighted && enabled) {
            case (false, true, _): .selected
            case (false, false, true): .hover
            default: nil
            }

        Group(subviews: accessory) { accessories in
            HStack(spacing: 0) {
                HStack(spacing: theme.spacing.item) {
                    leading
                    VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                        title.font(theme.typography.body).foregroundStyle(enabled ? theme.colors.primary : theme.colors.disabled).lineLimit(1)
                        subtitle?.font(theme.typography.caption).foregroundStyle(enabled ? theme.colors.secondary : theme.colors.disabled).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    trailing
                }.padding(.vertical, theme.spacing.xs).padding(.leading, theme.spacing.sm).padding(.trailing, accessories.isEmpty ? theme.spacing.sm : theme.spacing.item).collectionRowAction()
                accessories.isEmpty ? nil : HStack(spacing: theme.spacing.item) { accessories }.padding(.trailing, theme.spacing.sm).environment(\.collectionRowInteraction, nil)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).background { wash.map { role in shape.fill(theme.colors[role]).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity) } }.selectionCue(
            isSelected, in: shape
        ).accessibilityElement(children: .contain)
    }
}
