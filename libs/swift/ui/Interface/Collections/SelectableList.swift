internal import Appearance
internal import Foundation
public import Interaction
internal import Pointer
internal import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct SearchableCandidate: Equatable, Sendable {
    public let title: String
    public let keywords: [String]
    public let subtitle: String?

    public init(title: String, keywords: [String] = [], subtitle: String? = nil) {
        self.title = title
        self.keywords = keywords
        self.subtitle = subtitle
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CollectionRow<Leading: View, Trailing: View>: View {
    private let title: Text
    private let subtitle: Text?
    private let isSelected: Bool
    private let isHighlighted: Bool
    private let isEnabled: Bool
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.appearsActive) private var appearsActive

    public init(
        _ title: Text,
        subtitle: Text? = nil,
        isSelected: Bool = false,
        isHighlighted: Bool = false,
        isEnabled: Bool = true,
        @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() },
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.isHighlighted = isHighlighted
        self.isEnabled = isEnabled
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let washRole: Palette.InteractionWash? =
            switch (isSelected, isHighlighted) {
                case (true, _): .selected
                case (false, true): .hover
                case (false, false): nil
            }

        HStack(spacing: theme.spacing.item) {
            leading
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                title
                    .font(theme.typography.body)
                    .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                    .lineLimit(1)
                if let subtitle {
                    subtitle
                        .font(theme.typography.caption)
                        .foregroundStyle(isEnabled ? theme.colors.secondary : theme.colors.disabled)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: theme.spacing.sm)
            trailing
        }
        .padding(.horizontal, theme.spacing.sm)
        .padding(.vertical, theme.spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if let washRole {
                shape.fill(theme.colors[washRole])
                    .opacity(appearsActive ? 1.0 : 0.65)
            }
        }
        .selectionCue(isSelected, in: shape)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

public struct SelectableList<Item: Identifiable & Sendable, RowContent: View, EmptyContent: View>: View
where Item.ID: Hashable & Sendable {
    // --- [STATE]

    private let items: [Item]
    private let query: String
    private let candidate: ((Item) -> SearchableCandidate?)?
    private let isSelectable: (Item) -> Bool
    private let scrollStyle: ScrollViewportStyle
    private let scrollToken: ScrollToken?
    private let selectionModel: SelectionModel<Item.ID>
    private let onActivate: (@MainActor (Item) -> Void)?
    private let onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)?
    private let rowContent: (Item, Bool, Bool) -> RowContent
    private let emptyContent: EmptyContent

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    @State private var activeID: Item.ID?
    @State private var suppressPointerHover = false
    @State private var scrollPosition = ScrollPosition(idType: Item.ID.self)
    @State private var activeModifiers: EventModifiers = []

    public init(
        _ items: [Item],
        selectionModel: SelectionModel<Item.ID>,
        query: String = "",
        candidate: ((Item) -> SearchableCandidate?)? = nil,
        isSelectable: @escaping (Item) -> Bool = { _ in true },
        scrollStyle: ScrollViewportStyle = .default,
        scrollToken: ScrollToken? = nil,
        onActivate: (@MainActor (Item) -> Void)? = nil,
        onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)? = nil,
        @ContentBuilder row: @escaping (Item, _ isSelected: Bool, _ isHighlighted: Bool) -> RowContent,
        @ContentBuilder empty: () -> EmptyContent,
    ) {
        self.items = items
        self.selectionModel = selectionModel
        self.query = query
        self.candidate = candidate
        self.isSelectable = isSelectable
        self.scrollStyle = scrollStyle
        self.scrollToken = scrollToken
        self.onActivate = onActivate
        self.onSelectionChange = onSelectionChange
        self.rowContent = row
        self.emptyContent = empty()
    }

    // --- [BODY]

    public var body: some View {
        let allIDs = items.map(\.id)
        let visibleItems = filteredItems
        let eligibleIDs = visibleItems.filter(isSelectable).map(\.id)
        let orderedIDs = visibleItems.map(\.id)

        Group {
            if visibleItems.isEmpty {
                emptyContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(theme.spacing.contentPadding)
            } else {
                ScrollHost(style: scrollStyle, token: scrollToken) {
                    LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) {
                        ForEach(visibleItems) { item in
                            let selected = selectionModel.isSelected(item.id)
                            let highlighted = activeID == item.id
                            let enabled = isEnabled && isSelectable(item) && (selected || selectionModel.canSelect(item.id))

                            rowContent(item, selected, highlighted)
                                .id(item.id)
                                .contentShape(.rect)
                                .onRestFilteredHover(suppress: suppressPointerHover) { phase in
                                    switch phase {
                                        case .active:
                                            if enabled { activeID = item.id }
                                        case .ended:
                                            if activeID == item.id { activeID = nil }
                                    }
                                }
                                .onTapGesture(count: 2) {
                                    guard enabled else { return }
                                    handleClick(on: item, orderedIDs: orderedIDs, clickCount: 2)
                                }
                                .onTapGesture(count: 1) {
                                    guard enabled else { return }
                                    handleClick(on: item, orderedIDs: orderedIDs, clickCount: 1)
                                }
                                .accessibilityAddTraits(.isButton)
                        }
                    }
                    .padding(theme.spacing.xs)
                }
                .scrollPosition($scrollPosition)
            }
        }
        .focusable(isEnabled && !visibleItems.isEmpty)
        .onModifierKeysChanged { _, updated in
            activeModifiers = updated
        }
        .onRovingMoveCommand(axes: .vertical) { delta in
            moveFocus(delta: delta, eligibleIDs: eligibleIDs, orderedIDs: orderedIDs)
        }
        .onKeyPress(.return) {
            activateFocused(in: visibleItems) ? .handled : .ignored
        }
        .onChange(of: allIDs, initial: true) { _, ids in
            let previous = selectionModel.selectedIDs
            selectionModel.reconcile(validIDs: Set(ids))
            if selectionModel.selectedIDs != previous {
                onSelectionChange?(selectionModel.selectedIDs)
            }
        }
        .onChange(of: eligibleIDs, initial: true) { _, eligible in
            if activeID.map({ current in !eligible.contains(current) }) ?? true {
                activeID = selectionModel.focusID.flatMap { id in eligible.contains(id) ? id : nil } ?? eligible.first
            }
        }
        .onChange(of: activeID) { _, nextID in
            if let nextID {
                scrollPosition.scrollTo(id: nextID)
            }
        }
        .accessibilityElement(children: .contain)
    }

    // --- [FILTERING]

    private var filteredItems: [Item] {
        guard let candidate else { return items }
        let matcher = SearchMatcher(query, locale: locale)
        guard !matcher.isEmpty else { return items }
        return matcher.ranked(items) { item in
            candidate(item).map { entry in (entry.title, entry.keywords, entry.subtitle) }
        }
    }

    // --- [INTERACTION]

    private func handleClick(on item: Item, orderedIDs: [Item.ID], clickCount: Int) {
        suppressPointerHover = false
        let disposition = selectionModel.handleClick(
            on: item.id,
            in: orderedIDs,
            modifiers: activeModifiers,
            isWindowActive: appearsActive,
            clickCount: clickCount,
        )
        activeID = item.id
        onSelectionChange?(selectionModel.selectedIDs)
        if disposition == .activate || (!selectionModel.allowsMultipleSelection && clickCount == 1 && onActivate != nil && activeModifiers.isEmpty) {
            onActivate?(item)
        }
    }

    private func moveFocus(delta: RovingDelta, eligibleIDs: [Item.ID], orderedIDs: [Item.ID]) -> Bool {
        guard !eligibleIDs.isEmpty else { return false }
        let nextID: Item.ID? =
            switch delta {
                case .up: RovingFocus.step(in: eligibleIDs, current: activeID, offset: -1)
                case .down: RovingFocus.step(in: eligibleIDs, current: activeID, offset: 1)
                case .home: eligibleIDs.first
                case .end: eligibleIDs.last
                case .pageUp(let count): RovingFocus.step(in: eligibleIDs, current: activeID, offset: -count)
                case .pageDown(let count): RovingFocus.step(in: eligibleIDs, current: activeID, offset: count)
                case .left, .right: nil
            }
        guard let nextID else { return false }
        suppressPointerHover = true
        activeID = nextID
        if activeModifiers.contains(.shift), selectionModel.allowsMultipleSelection {
            selectionModel.extendSelection(to: nextID, in: orderedIDs)
        } else {
            selectionModel.replaceSelection(with: [nextID])
        }
        onSelectionChange?(selectionModel.selectedIDs)
        return true
    }

    private func activateFocused(in visibleItems: [Item]) -> Bool {
        guard let targetID = activeID ?? selectionModel.focusID ?? selectionModel.selectedIDs.first,
            let item = visibleItems.first(where: { entry in entry.id == targetID }),
            isSelectable(item)
        else { return false }
        onActivate?(item)
        return true
    }
}

extension SelectableList where EmptyContent == ContentUnavailableView<Label<Text, Image>, EmptyView, EmptyView> {
    public init(
        _ items: [Item],
        selectionModel: SelectionModel<Item.ID>,
        query: String = "",
        candidate: ((Item) -> SearchableCandidate?)? = nil,
        isSelectable: @escaping (Item) -> Bool = { _ in true },
        scrollStyle: ScrollViewportStyle = .default,
        scrollToken: ScrollToken? = nil,
        onActivate: (@MainActor (Item) -> Void)? = nil,
        onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)? = nil,
        @ContentBuilder row: @escaping (Item, _ isSelected: Bool, _ isHighlighted: Bool) -> RowContent,
    ) {
        self.init(
            items,
            selectionModel: selectionModel,
            query: query,
            candidate: candidate,
            isSelectable: isSelectable,
            scrollStyle: scrollStyle,
            scrollToken: scrollToken,
            onActivate: onActivate,
            onSelectionChange: onSelectionChange,
            row: row,
        ) {
            ContentUnavailableView {
                Label(String(localized: "No matches", bundle: .module), systemImage: "magnifyingglass")
            }
        }
    }
}
