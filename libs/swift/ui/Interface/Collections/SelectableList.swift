internal import AppKit
internal import Appearance
public import Interaction
internal import OrderedCollections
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SelectionModel {
    func moveListFocus(_ delta: RovingDelta, in eligibleIDs: [ID], current: ID?, modifiers: EventModifiers = []) -> ID? {
        let target: ID? =
            switch delta {
                case .up: RovingFocus.step(in: eligibleIDs, current: current, offset: -1)
                case .down: RovingFocus.step(in: eligibleIDs, current: current, offset: 1)
                case .home: eligibleIDs.first
                case .end: eligibleIDs.last
                case .pageUp(let count): RovingFocus.step(in: eligibleIDs, current: current, offset: -max(1, count))
                case .pageDown(let count): RovingFocus.step(in: eligibleIDs, current: current, offset: max(1, count))
                case .left, .right: nil
            }
        guard let target else { return nil }
        if modifiers.contains(.shift), allowsMultipleSelection {
            extendSelection(to: target, in: eligibleIDs)
        } else {
            handleClick(on: target, in: eligibleIDs)
        }
        return target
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
    // --- [TYPES]

    private enum Visibility {
        case all
        case filtered([Item])
        case ranked(query: String, candidate: (Item) -> SearchableCandidate?)
    }

    // --- [STATE]

    private let items: [Item]
    private let visibility: Visibility
    private let isSelectable: (Item) -> Bool
    private let scrollIndicators: ScrollIndicatorVisibility
    private let maxFittedHeight: CGFloat?
    private let highlightedID: Binding<Item.ID?>?
    private let sectionsByItem: [Item.ID: SectionConfiguration]
    private let selectionModel: SelectionModel<Item.ID>
    private let onActivate: (@MainActor (Item) -> Void)?
    private let onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)?
    private let rowContent: (Item, Bool, Bool) -> RowContent
    private let emptyContent: EmptyContent

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    @FocusState private var isFocused: Bool
    @State private var localHighlightedID: Item.ID?
    @State private var hoveredID: Item.ID?
    @State private var contentHeight: CGFloat?
    @State private var scrollPosition = ScrollPosition(idType: Item.ID.self)
    @State private var activeModifiers: EventModifiers = []

    public init(
        _ items: [Item],
        selectionModel: SelectionModel<Item.ID>,
        visibleItems: [Item]? = nil,
        query: String = "",
        candidate: ((Item) -> SearchableCandidate?)? = nil,
        isSelectable: @escaping (Item) -> Bool = { _ in true },
        scrollIndicators: ScrollIndicatorVisibility = .automatic,
        maxFittedHeight: CGFloat? = nil,
        highlightedID: Binding<Item.ID?>? = nil,
        sectionsByItem: [Item.ID: SectionConfiguration] = [:],
        onActivate: (@MainActor (Item) -> Void)? = nil,
        onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)? = nil,
        @ContentBuilder row: @escaping (Item, _ isSelected: Bool, _ isHighlighted: Bool) -> RowContent,
        @ContentBuilder empty: () -> EmptyContent = { ContentUnavailableView.search },
    ) {
        self.items = items
        self.selectionModel = selectionModel
        visibility =
            switch (visibleItems, candidate) {
                case (let visible?, _): .filtered(visible)
                case (nil, let candidate?): .ranked(query: query, candidate: candidate)
                case (nil, nil): .all
            }
        self.isSelectable = isSelectable
        self.scrollIndicators = scrollIndicators
        self.maxFittedHeight = maxFittedHeight.flatMap { height in height.isFinite && height > 0 ? height : nil }
        self.highlightedID = highlightedID
        self.sectionsByItem = sectionsByItem
        self.onActivate = onActivate
        self.onSelectionChange = onSelectionChange
        self.rowContent = row
        self.emptyContent = empty()
    }

    // --- [BODY]

    private var highlight: Binding<Item.ID?> { highlightedID ?? $localHighlightedID }

    public var body: some View {
        let allIDs = items.map(\.id)
        let sections = OrderedDictionary(grouping: filteredItems) { item in sectionsByItem[item.id]?.id }
        let eligibleItems = sections.values.flatMap { group in
            group.filter { item in isSelectable(item) && selectionModel.canSelect(item.id) }
        }
        let eligibleIDs = eligibleItems.map(\.id)
        let eligibleIDSet = Set(eligibleIDs)
        let activeID = highlight.wrappedValue

        ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.spacing.xxs, pinnedViews: .sectionHeaders) {
                if sections.isEmpty {
                    emptyContent
                        .frame(maxWidth: .infinity)
                        .padding(theme.spacing.contentPadding)
                } else {
                    ForEach(sections.elements, id: \.key) { section in
                        Section {
                            ForEach(section.value) { item in
                                row(item, eligibleIDs: eligibleIDs, enabled: eligibleIDSet.contains(item.id))
                            }
                        } header: {
                            if let item = section.value.first, let configuration = sectionsByItem[item.id], !configuration.header.isEmpty {
                                configuration.header
                                    .font(theme.typography.caption)
                                    .foregroundStyle(theme.colors.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(theme.spacing.xs)
                                    .background(theme.colors.surface)
                                    .accessibilityAddTraits(.isHeader)
                            }
                        }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(theme.spacing.xs)
            .onGeometryChange(for: CGFloat?.self) { [maxFittedHeight] proxy in
                maxFittedHeight.map { min($0, proxy.size.height) }
            } action: { height in
                contentHeight = height
            }
        }
        .scrollIndicators(scrollIndicators)
        .scrollBounceBehavior(.basedOnSize)
        .scrollPosition($scrollPosition)
        .frame(maxHeight: maxFittedHeight.map { min($0, contentHeight ?? $0) })
        .focusable(isEnabled && !eligibleItems.isEmpty)
        .focused($isFocused)
        .focusEffectDisabled()
        .focusVisibleRing(isFocused: isFocused)
        .onModifierKeysChanged { _, updated in activeModifiers = updated }
        .onRovingMoveCommand(axes: .vertical) { delta in
            let before = selectionModel.selectedIDs
            guard let next = selectionModel.moveListFocus(delta, in: eligibleIDs, current: activeID, modifiers: activeModifiers) else { return false }
            hoveredID = nil
            highlight.wrappedValue = next
            if before != selectionModel.selectedIDs { onSelectionChange?(selectionModel.selectedIDs) }
            return true
        }
        .onKeyPress(.return, phases: .down) { _ in
            guard isEnabled, let targetID = activeID, let item = eligibleItems.first(where: { entry in entry.id == targetID }) else { return .ignored }
            if let onActivate {
                onActivate(item)
            } else {
                let before = selectionModel.selectedIDs
                selectionModel.handleClick(on: item.id, in: eligibleIDs)
                if before != selectionModel.selectedIDs { onSelectionChange?(selectionModel.selectedIDs) }
            }
            return .handled
        }
        .onChange(of: allIDs, initial: true) { _, ids in
            let previous = selectionModel.selectedIDs
            selectionModel.reconcile(validIDs: Set(ids))
            if selectionModel.selectedIDs != previous {
                onSelectionChange?(selectionModel.selectedIDs)
            }
        }
        .onChange(of: eligibleIDs, initial: true) { _, eligible in
            if activeID.map(eligible.contains) != true {
                highlight.wrappedValue = eligible.first(where: selectionModel.isSelected) ?? eligible.first
            }
        }
        .onChange(of: activeID, initial: true) { _, nextID in
            hoveredID = nil
            if let nextID { scrollPosition.scrollTo(id: nextID) }
        }
        .accessibilityElement(children: .contain)
        .trackFocusModality()
    }

    private func row(_ item: Item, eligibleIDs: [Item.ID], enabled: Bool) -> some View {
        let selected = selectionModel.isSelected(item.id)
        let highlighted = (hoveredID ?? highlight.wrappedValue) == item.id

        return Button {
            let event = NSApplication.shared.currentEvent
            let pointerEvent = event.flatMap { current in
                [.leftMouseDown, .leftMouseUp].contains(current.type) ? current : nil
            }
            let clickCount = pointerEvent?.clickCount ?? 1
            let modifiers = pointerEvent.map { current in EventModifiers(appKitFlags: current.modifierFlags) } ?? activeModifiers
            let before = selectionModel.selectedIDs
            if highlightedID == nil { isFocused = true }
            let disposition = selectionModel.handleClick(on: item.id, in: eligibleIDs, modifiers: modifiers, isWindowActive: appearsActive, clickCount: clickCount)
            guard disposition != .ignore else { return }
            highlight.wrappedValue = item.id
            if before != selectionModel.selectedIDs { onSelectionChange?(selectionModel.selectedIDs) }
            if modifiers.isDisjoint(with: [.shift, .command, .control, .option]),
                selectionModel.allowsMultipleSelection ? clickCount == 2 && disposition == .activate : clickCount == 1
            {
                onActivate?(item)
            }
        } label: {
            rowContent(item, selected, highlighted)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!enabled)
        .id(item.id)
        .onRestFilteredHover { phase in
            switch phase {
                case .active:
                    if enabled { hoveredID = item.id }
                case .ended:
                    if hoveredID == item.id { hoveredID = nil }
            }
        }
    }

    // --- [FILTERING]

    private var filteredItems: [Item] {
        switch visibility {
            case .all: return items
            case .filtered(let visible): return visible
            case .ranked(let query, let candidate):
                let matcher = SearchMatcher(query, locale: locale)
                return matcher.isEmpty
                    ? items
                    : matcher.ranked(items) { item in
                        candidate(item).map { entry in (entry.title, entry.keywords, entry.subtitle) }
                    }
        }
    }
}
