internal import Appearance
internal import ConcurrencyExtras
public import Foundation
internal import Interaction
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private struct SettingsPane: Identifiable, Sendable {
    let id: AnyHashableSendable
    let title: LocalizedStringResource
    let systemImage: String
    let subtitle: LocalizedStringResource?
    let keywords: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var settingsPane: SettingsPane? }

extension View {
    public func settingsPane(
        _ title: LocalizedStringResource, systemImage: String, id: (any Hashable & Sendable)? = nil, subtitle: LocalizedStringResource? = nil, keywords: [String] = []
    ) -> some View { containerValue(\.settingsPane, SettingsPane(id: AnyHashableSendable(id ?? title.key), title: title, systemImage: systemImage, subtitle: subtitle, keywords: keywords)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SettingsShell<Selection: Hashable & Sendable, Content: View>: View {
    private let selection: Binding<Selection>?
    private let sidebarWidth: CGFloat
    private let isSearchable: Bool
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.locale) private var locale
    @State private var query = ""
    @State private var selectionModel = SelectionModel<AnyHashableSendable>(allowsMultipleSelection: false, allowsEmptySelection: false)

    public init(selection: Binding<Selection>? = Binding<Never>?.none, sidebarWidth: CGFloat = 220, isSearchable: Bool = true, @ContentBuilder content: () -> Content) {
        self.selection = selection
        self.sidebarWidth = sidebarWidth.isFinite && sidebarWidth > 0 ? sidebarWidth : 220
        self.isSearchable = isSearchable
        self.content = content()
    }

    public var body: some View {
        let requestedID = selection.map { binding in AnyHashableSendable(binding.wrappedValue) }

        Group(sections: content) { sections in
            let entries = sections.flatMap { section in section.content.compactMap { subview in subview.containerValues.settingsPane.map { pane in (pane: pane, subview: subview, section: section) } }
            }
            let requested = entries.first { entry in entry.pane.id == requestedID }
            let active = entries.first { entry in selectionModel.isSelected(entry.pane.id) } ?? requested ?? entries.first

            HStack(spacing: 0) {
                sidebar(entries.map(\.pane), sections: Dictionary(entries.map { entry in (entry.pane.id, entry.section) }) { first, _ in first }).frame(width: sidebarWidth).background(
                    theme.colors.surface)

                Rectangle().fill(theme.colors.borderSubtle).frame(width: pixelLength).accessibilityHidden(true)

                ScrollView { active?.subview.padding(theme.spacing.xl).frame(maxWidth: .infinity, alignment: .topLeading) }.frame(maxWidth: .infinity, maxHeight: .infinity).background(
                    theme.colors.canvas)
            }.onChange(of: requestedID, initial: true) { activate((requested ?? active)?.pane.id) }.onChange(of: active?.pane.id) { _, id in activate(id) }
        }.trackFocusModality()
    }

    private func activate(_ id: AnyHashableSendable?) {
        id.map { id in selectionModel.replaceSelection(with: [id]) }
        id.flatMap { id in id.base as? Selection }.flatMap { value in value == selection?.wrappedValue ? nil : value }.map { value in selection?.wrappedValue = value }
    }

    private func sidebar(_ panes: [SettingsPane], sections: [AnyHashableSendable: SectionConfiguration]) -> some View {
        let matcher = SearchMatcher(query, locale: locale)
        let matches = matcher.isEmpty ? panes : matcher.ranked(panes) { pane in (String(localized: pane.title), pane.keywords, pane.subtitle.map { subtitle in String(localized: subtitle) }) }
        let visible = OrderedDictionary(grouping: matches) { pane in sections[pane.id]?.id }.values.flatMap(\.self)
        let highlightedID = (visible.first { pane in selectionModel.isSelected(pane.id) } ?? visible.first)?.id

        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            isSearchable
                ? FieldControl(.search, mode: .search($query, onSubmit: { activate(highlightedID) }), chrome: .glass).onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                    let delta: RovingDelta? =
                        switch (press.key, press.modifiers.isDisjoint(with: [.command, .control, .option, .shift])) {
                        case (.upArrow, true): .up
                        case (.downArrow, true): .down
                        default: nil
                        }
                    return delta.flatMap { delta in selectionModel.moveListFocus(delta, in: visible.map(\.id), current: highlightedID) }.map { _ in .handled } ?? .ignored
                }.padding([.horizontal, .top], theme.spacing.sm) : nil

            SelectableList(panes, selectionModel: selectionModel, visibleItems: visible, highlightedID: .constant(highlightedID), sectionsByItem: sections) { pane, isSelected, isHighlighted in
                CollectionRow(Text(pane.title), subtitle: pane.subtitle.map { subtitle in Text(subtitle) }, isSelected: isSelected, isHighlighted: isHighlighted) {
                    Image(systemName: pane.systemImage).foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
                }
            }
        }
    }
}
