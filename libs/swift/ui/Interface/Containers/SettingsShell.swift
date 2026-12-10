internal import Appearance
public import Foundation
internal import Interaction
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct SettingsPaneDescriptor: Identifiable, Equatable, Sendable {
    public let id: AnyHashableSendable
    public let title: LocalizedStringResource
    public let systemImage: String
    public let subtitle: LocalizedStringResource?
    public let keywords: [String]

    public init<ID: Hashable & Sendable>(
        id: ID,
        title: LocalizedStringResource,
        systemImage: String,
        subtitle: LocalizedStringResource? = nil,
        keywords: [String] = [],
    ) {
        self.id = AnyHashableSendable(id)
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.keywords = keywords
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues {
    @Entry public var settingsPane: SettingsPaneDescriptor?
}

extension View {
    public func settingsPane<ID: Hashable & Sendable>(
        id: ID,
        title: LocalizedStringResource,
        systemImage: String,
        subtitle: LocalizedStringResource? = nil,
        keywords: [String] = [],
    ) -> some View {
        containerValue(
            \.settingsPane,
            SettingsPaneDescriptor(
                id: id,
                title: title,
                systemImage: systemImage,
                subtitle: subtitle,
                keywords: keywords,
            ),
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SettingsShell<Selection: Hashable & Sendable, Content: View>: View {
    @Binding private var selection: Selection
    private let sidebarWidth: CGFloat
    private let isSearchable: Bool
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.locale) private var locale

    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var highlightedID: AnyHashableSendable?
    @State private var selectionModel = SelectionModel<AnyHashableSendable>(
        allowsMultipleSelection: false,
        allowsEmptySelection: false,
    )

    public init(
        selection: Binding<Selection>,
        sidebarWidth: CGFloat = 220,
        isSearchable: Bool = true,
        @ContentBuilder content: () -> Content,
    ) {
        _selection = selection
        self.sidebarWidth = sidebarWidth.isFinite && sidebarWidth > 0 ? sidebarWidth : 220
        self.isSearchable = isSearchable
        self.content = content()
    }

    // --- [BODY]

    public var body: some View {
        let selectedKey = AnyHashableSendable(selection)

        Group(sections: content) { sections in
            let panes = sections.flatMap { section in
                section.content.compactMap { subview in
                    subview.containerValues.settingsPane.flatMap { descriptor in
                        descriptor.id.unwrap(as: Selection.self).map { _ in (descriptor: descriptor, subview: subview, section: section) }
                    }
                }
            }
            let entries = panes.map(\.descriptor)
            let sectionsByItem = Dictionary(panes.map { pane in (pane.descriptor.id, pane.section) }, uniquingKeysWith: { first, _ in first })
            let activePane = panes.first { pane in pane.descriptor.id == selectedKey } ?? panes.first
            let activeKey = activePane?.descriptor.id

            HStack(spacing: 0) {
                sidebar(entries: entries, sectionsByItem: sectionsByItem)
                    .frame(width: sidebarWidth)
                    .background(theme.colors.surface)

                Rectangle()
                    .fill(theme.colors.borderSubtle)
                    .frame(width: pixelLength)
                    .accessibilityHidden(true)

                ScrollView {
                    if let activePane {
                        activePane.subview
                            .padding(theme.spacing.xl)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.colors.canvas)
            }
            .onChange(of: [Optional(selectedKey), activeKey], initial: true) {
                guard let activeKey, let typed = activeKey.unwrap(as: Selection.self) else { return }
                if selection != typed { selection = typed }
                if !selectionModel.isSelected(activeKey) {
                    selectionModel.replaceSelection(with: [activeKey])
                }
                highlightedID = activeKey
            }
        }
        .trackFocusModality()
    }

    private func sidebar(
        entries: [SettingsPaneDescriptor],
        sectionsByItem: [AnyHashableSendable: SectionConfiguration],
    ) -> some View {
        let matcher = SearchMatcher(query, locale: locale)
        let visible =
            matcher.isEmpty
            ? entries
            : matcher.ranked(entries) { descriptor in
                (String(localized: descriptor.title), descriptor.keywords, descriptor.subtitle.map { String(localized: $0) })
            }
        let sections = OrderedDictionary(grouping: visible) { descriptor in sectionsByItem[descriptor.id]?.id }
        let eligible = sections.values.flatMap { group in group.map(\.id) }

        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            if isSearchable {
                HStack(spacing: theme.spacing.xs) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(theme.colors.secondary)
                        .accessibilityHidden(true)
                    TextField(.search, text: $query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                            guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else { return .ignored }
                            guard let next = selectionModel.moveListFocus(press.key == .upArrow ? .up : .down, in: eligible, current: highlightedID),
                                let typed = next.unwrap(as: Selection.self)
                            else { return .ignored }
                            highlightedID = next
                            selection = typed
                            return .handled
                        }
                        .onSubmit {
                            let target = highlightedID.flatMap { eligible.contains($0) ? $0 : nil } ?? eligible.first
                            if let typed = target?.unwrap(as: Selection.self) { selection = typed }
                        }
                    if !query.isEmpty {
                        FieldClearButton(label: LocalizedStringResource("Clear search", bundle: .module)) { query = "" }
                    }
                }
                .modifier(FieldChromeModifier(chrome: .glass, isFocused: searchFocused))
                .padding([.horizontal, .top], theme.spacing.sm)
            }

            SelectableList(
                entries,
                selectionModel: selectionModel,
                visibleItems: visible,
                highlightedID: $highlightedID,
                sectionsByItem: sectionsByItem,
                onSelectionChange: { selected in
                    if let typed = selected.first?.unwrap(as: Selection.self) { selection = typed }
                },
            ) { descriptor, isSelected, isHighlighted in
                CollectionRow(
                    Text(descriptor.title),
                    subtitle: descriptor.subtitle.map { subtitle in Text(subtitle) },
                    isSelected: isSelected,
                    isHighlighted: isHighlighted,
                ) {
                    Image(systemName: descriptor.systemImage)
                        .foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary)
                        .frame(minWidth: theme.spacing.lg)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}
