internal import Algorithms
internal import AppKit
internal import Foundation
internal import OrderedCollections
public import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum ListSelection<ID: Hashable & Sendable>: Sendable {
    case native(Binding<Set<ID>>)
    case managed(SelectionModel<ID>)
    case activation(selected: Set<ID> = [])

    @MainActor var selectedIDs: Set<ID> {
        switch self {
        case .native(let binding): binding.wrappedValue
        case .managed(let model): model.selectedIDs
        case .activation(let ids): ids
        }
    }
}

private struct CollectionRowInteraction {
    let isSelectable: Bool
    let hasNativeSelection: Bool
    let rovesFocus: Bool
    let activate: (@MainActor (NSEvent?) -> Void)?
    var hover: (suppress: Bool, perform: @MainActor (HoverPhase) -> Void)?
}

extension EnvironmentValues { @Entry fileprivate var collectionRowInteraction: CollectionRowInteraction? }

private struct ListSelectionProjection<Occurrence: Hashable, Key: Hashable> {
    let valid: OrderedSet<Key>
    let visible: OrderedDictionary<Occurrence, Key>

    init(eligible: OrderedDictionary<Occurrence, Key>, shown: some Sequence<Occurrence>) {
        valid = OrderedSet(eligible.values)
        visible = OrderedDictionary(uniqueKeysWithValues: shown.compactMap { id in eligible[id].map { (id, $0) } })
    }

    func representatives(of selected: Set<Key>, preferring preferred: Set<Occurrence>) -> [Occurrence] {
        let preferredKeys = Set(preferred.compactMap { visible[$0] })
        return visible.lazy.filter { row in selected.contains(row.value) && (preferred.contains(row.key) || !preferredKeys.contains(row.value)) }.uniqued(on: \.value).map(\.key)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func collectionRowAction() -> some View { modifier(CollectionRowAction()) } }

extension Binding {
    func visibleSelection<ID: Hashable & Sendable>(in eligible: Set<ID>, visible: Set<ID>, permitsChanges: Bool) -> Self where Value == Set<ID> {
        Binding(
            get: { wrappedValue.intersection(visible) },
            set: { ids, transaction in
                let current = wrappedValue
                let updated = current.intersection(eligible).subtracting(visible).union(ids.intersection(visible))
                switch (permitsChanges, updated != current) {
                case (true, true): self.transaction(transaction).wrappedValue = updated
                default: break
                }
            })
    }
}

extension RovingDelta {
    func listTarget<ID: Hashable>(in eligibleIDs: [ID], current: ID?) -> ID? {
        switch self {
        case .up: RovingFocus.step(in: eligibleIDs, current: current, offset: -1)
        case .down: RovingFocus.step(in: eligibleIDs, current: current, offset: 1)
        case .home: eligibleIDs.first
        case .end: eligibleIDs.last
        case .pageUp(let count): RovingFocus.step(in: eligibleIDs, current: current, offset: -max(1, count))
        case .pageDown(let count): RovingFocus.step(in: eligibleIDs, current: current, offset: max(1, count))
        case .left, .right: nil
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct CollectionRowAction: ViewModifier {
    @Environment(\.collectionRowInteraction) private var interaction
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    @ViewBuilder func body(content: Content) -> some View {
        switch (interaction, interaction?.activate) {
        case (let interaction?, let activate?):
            let button = Button {
                let click = NSApplication.shared.currentEvent.flatMap { event in event.type == .leftMouseUp || event.type == .leftMouseDown ? event : nil }
                activate(click)
            } label: {
                content.environment(\.collectionRowInteraction, nil).contentShape(.rect)
            }.buttonStyle(.plain).focusable(!interaction.rovesFocus, interactions: .activate).focused($isFocused).focusEffectDisabled().focusVisibleRing(
                isFocused: !interaction.rovesFocus && isFocused
            ).accessibilityAction(.default) { (isEnabled ? activate : nil)?(nil) }.allowsWindowActivationEvents()
            switch interaction.hover {
            case let hover?: button.onRestFilteredHover(suppress: hover.suppress, perform: hover.perform)
            case nil: button
            }
        default: content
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
            let toggle: @MainActor (NSEvent?) -> Void = { _ in
                let current = selection.wrappedValue
                selection.wrappedValue = current.contains(key) ? current.subtracting([key]) : current.union([key])
            }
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
                }.environment(\.collectionRowInteraction, nil).padding(.vertical, theme.spacing.xs).padding(.leading, theme.spacing.sm).padding(
                    .trailing, accessories.isEmpty ? theme.spacing.sm : theme.spacing.item
                ).collectionRowAction()
                accessories.isEmpty ? nil : HStack(spacing: theme.spacing.item) { accessories }.padding(.trailing, theme.spacing.sm).environment(\.collectionRowInteraction, nil)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).background { wash.map { role in shape.fill(theme.colors[role]).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity) } }.selectionCue(
            isSelected, in: shape
        ).accessibilityElement(children: .contain)
    }
}

@MainActor private final class SelectableListProjectionCache<Item: Identifiable & Sendable, SelectionID: Hashable & Sendable> where Item.ID: Sendable {
    enum DataKey: Equatable {
        case explicit(AnyHashable)
        case instance(UUID)
    }

    struct BaseKey: Equatable {
        let data: DataKey
        let query: String?
        let locale: Locale
        let isHierarchical: Bool
    }

    struct BaseProjection {
        let generation: UInt64
        let hierarchy: ListHierarchy<Item>
        let matches: [ListHierarchy<Item>.Row]?
        let filteredIDs: Set<Item.ID>?
        let included: Set<Item.ID>?
        let eligible: OrderedDictionary<Item.ID, SelectionID>
    }

    struct ViewKey: Equatable {
        let baseGeneration: UInt64
        let expanded: Set<Item.ID>
        let collapsedMatches: Set<Item.ID>
        let sectionKeys: [Item.ID: SectionConfiguration.ID]
    }

    struct ViewProjection {
        let expanded: Set<Item.ID>
        let rows: [ListHierarchy<Item>.Row]
        let sections: OrderedDictionary<SectionConfiguration.ID?, [ListHierarchy<Item>.Row]>
        let projected: ListSelectionProjection<Item.ID, SelectionID>
        let disclosures: Set<Item.ID>
        let navigable: OrderedSet<Item.ID>
    }

    private var generation: UInt64 = 0
    private var base: (key: BaseKey, value: BaseProjection)?
    private var view: (key: ViewKey, value: ViewProjection)?

    func resolveBase(
        dataKey: DataKey, items: [Item], children: ((Item) -> [Item]?)?, isHierarchical: Bool, query: String?, locale: Locale, match: (ListHierarchy<Item>) -> [ListHierarchy<Item>.Row]?,
        eligibleKey: (Item) -> SelectionID?
    ) -> BaseProjection {
        let key = BaseKey(data: dataKey, query: query, locale: locale, isHierarchical: isHierarchical)
        switch base {
        case let hit? where hit.key == key: return hit.value
        default:
            generation &+= 1
            let hierarchy = ListHierarchy(items, children: children)
            let matches = match(hierarchy)
            let filteredIDs = isHierarchical ? matches.map { matches in Set(matches.map(\.id)) } : nil
            let included = filteredIDs.map(hierarchy.includingAncestors)
            let eligible = hierarchy.rows.compactMapValues { row in eligibleKey(row.item) }
            let computed = BaseProjection(generation: generation, hierarchy: hierarchy, matches: matches, filteredIDs: filteredIDs, included: included, eligible: eligible)
            base = (key, computed)
            return computed
        }
    }

    func resolveView(
        base: BaseProjection, isHierarchical: Bool, expandedSelection: Set<Item.ID>, collapsedMatches: Set<Item.ID>, sectionsByItem: [Item.ID: SectionConfiguration],
        canExpand: (ListHierarchy<Item>, Item.ID, Set<Item.ID>?) -> Bool
    ) -> ViewProjection {
        let sectionKeys = sectionsByItem.mapValues(\.id)
        let key = ViewKey(baseGeneration: base.generation, expanded: expandedSelection, collapsedMatches: collapsedMatches, sectionKeys: sectionKeys)
        switch view {
        case let hit? where hit.key == key: return hit.value
        default:
            let expanded = base.included.map { matches in matches.subtracting(collapsedMatches) } ?? expandedSelection
            let rows = isHierarchical || base.matches == nil ? base.hierarchy.visible(expanded: expanded, including: base.included) : base.matches ?? []
            let sections = OrderedDictionary(grouping: rows) { row in sectionsByItem[row.root]?.id }
            let shown = sections.values.joined().map(\.id)
            let projected = ListSelectionProjection(eligible: base.eligible, shown: shown)
            let disclosures = Set(shown.filter { canExpand(base.hierarchy, $0, base.included) })
            let navigable = OrderedSet(shown.filter { projected.visible[$0] != nil || disclosures.contains($0) })
            let computed = ViewProjection(expanded: expanded, rows: rows, sections: sections, projected: projected, disclosures: disclosures, navigable: navigable)
            view = (key, computed)
            return computed
        }
    }
}

public struct SelectableList<Item: Identifiable & Sendable, SelectionID: Hashable & Sendable, RowContent: View, EmptyContent: View>: View where Item.ID: Sendable {
    // --- [TYPES]

    private enum Visibility {
        case all
        case filtered([Item])
        case ranked(query: String, candidate: (Item) -> SearchableCandidate?)

        var queryText: String? {
            switch self {
            case .ranked(let query, _): query
            case .all, .filtered: nil
            }
        }
    }

    // --- [STATE]

    private let items: [Item]
    private let children: ((Item) -> [Item]?)?
    private let revision: AnyHashable?
    private let instanceToken = UUID()
    private let isHierarchical: Bool
    private let expanded: Binding<Set<Item.ID>>?
    private let visibility: Visibility
    private let isSelectable: (Item) -> Bool
    private let isExpandable: (Item) -> Bool
    private let scrollIndicators: ScrollIndicatorVisibility
    private let maxFittedHeight: CGFloat?
    private let highlightedID: Binding<Item.ID?>?
    private let viewport: Binding<ScrollPosition>?
    private let sectionsByItem: [Item.ID: SectionConfiguration]
    private let selection: ListSelection<SelectionID>
    private let selectionKey: KeyPath<Item, SelectionID>
    private let onActivate: (@MainActor (Item) -> Void)?
    private let onSelectAll: (@MainActor () -> Bool)?
    private let onSelectionChange: (@MainActor (Set<SelectionID>) -> Void)?
    private let onVisibleItemsChange: (@MainActor ([Item.ID]) -> Void)?
    private let canMove: (Item, Item.ID?, Item.ID?) -> Bool
    private var applyMove: (@MainActor ([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Bool)?
    private let rowContent: (Item, Bool, Bool) -> RowContent
    private let emptyContent: EmptyContent

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    @FocusState private var isFocused: Bool
    @FocusState private var focusedDisclosureID: Item.ID?
    @State private var localHighlightedID: Item.ID?
    @State private var localExpanded: Set<Item.ID> = []
    @State private var collapsedMatches: Set<Item.ID> = []
    @State private var hoveredID: Item.ID?
    @State private var visibleRows: Set<Item.ID> = []
    @State private var isScrolling = false
    @State private var isDragging = false
    @State private var contentHeight: CGFloat?
    @State private var scrollPosition = ScrollPosition(idType: Item.ID.self)
    @State private var nativeSelectedRows: Set<Item.ID> = []
    @State private var selectionAnchor: Item.ID?
    @State private var projectionCache = SelectableListProjectionCache<Item, SelectionID>()
    @Namespace private var dragScope

    public init(
        _ items: [Item], selection: ListSelection<SelectionID>, selectionKey: KeyPath<Item, SelectionID>, revision: AnyHashable? = nil, children: ((Item) -> [Item]?)? = nil,
        expanded: Binding<Set<Item.ID>>? = nil, visibleItems: [Item]? = nil, query: String = "", candidate: ((Item) -> SearchableCandidate?)? = nil,
        isSelectable: @escaping (Item) -> Bool = { _ in true }, isExpandable: @escaping (Item) -> Bool = { _ in true }, scrollIndicators: ScrollIndicatorVisibility = .automatic,
        maxFittedHeight: CGFloat? = nil, highlightedID: Binding<Item.ID?>? = nil, viewport: Binding<ScrollPosition>? = nil, sectionsByItem: [Item.ID: SectionConfiguration] = [:],
        onActivate: (@MainActor (Item) -> Void)? = nil, onSelectAll: (@MainActor () -> Bool)? = nil, onSelectionChange: (@MainActor (Set<SelectionID>) -> Void)? = nil,
        onVisibleItemsChange: (@MainActor ([Item.ID]) -> Void)? = nil, canMove: @escaping (Item, Item.ID?, Item.ID?) -> Bool = { _, _, _ in true },
        onMove: (@MainActor ([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Bool)? = nil,
        @ContentBuilder row: @escaping (Item, _ isSelected: Bool, _ isHighlighted: Bool) -> RowContent, @ContentBuilder empty: () -> EmptyContent = { ContentUnavailableView.search }
    ) {
        self.items = items
        self.children = children
        self.revision = revision
        isHierarchical = children != nil
        self.expanded = expanded
        self.selection = selection
        self.selectionKey = selectionKey
        visibility =
            switch (visibleItems, candidate) {
            case (let visible?, _): .filtered(visible)
            case (nil, let candidate?): .ranked(query: query, candidate: candidate)
            case (nil, nil): .all
            }
        self.isSelectable = isSelectable
        self.isExpandable = isExpandable
        self.scrollIndicators = scrollIndicators
        self.maxFittedHeight = maxFittedHeight.flatMap { height in height.isFinite && height > 0 ? height : nil }
        self.highlightedID = highlightedID
        self.viewport = viewport
        self.sectionsByItem = sectionsByItem
        self.onActivate = onActivate
        self.onSelectAll = onSelectAll
        self.onSelectionChange = onSelectionChange
        self.onVisibleItemsChange = onVisibleItemsChange
        self.canMove = canMove
        applyMove = onMove
        self.rowContent = row
        self.emptyContent = empty()
    }

    public init(
        _ items: Binding<[Item]>, selection: ListSelection<SelectionID>, selectionKey: KeyPath<Item, SelectionID>, revision: AnyHashable? = nil, children: WritableKeyPath<Item, [Item]?>? = nil,
        expanded: Binding<Set<Item.ID>>? = nil, isSelectable: @escaping (Item) -> Bool = { _ in true }, isExpandable: @escaping (Item) -> Bool = { _ in true }, highlightedID: Binding<Item.ID?>? = nil,
        viewport: Binding<ScrollPosition>? = nil, canMove: @escaping (Item, Item.ID?, Item.ID?) -> Bool = { _, _, _ in true }, onActivate: (@MainActor (Item) -> Void)? = nil,
        onSelectionChange: (@MainActor (Set<SelectionID>) -> Void)? = nil, @ContentBuilder row: @escaping (Item, _ isSelected: Bool, _ isHighlighted: Bool) -> RowContent,
        @ContentBuilder empty: () -> EmptyContent = { ContentUnavailableView.search }
    ) {
        let descendants: ((Item) -> [Item]?)? = children.map { path in { $0[keyPath: path] } }
        self.init(
            items.wrappedValue, selection: selection, selectionKey: selectionKey, revision: revision, children: descendants, expanded: expanded, isSelectable: isSelectable, isExpandable: isExpandable,
            highlightedID: highlightedID, viewport: viewport, onActivate: onActivate, onSelectionChange: onSelectionChange, canMove: canMove, row: row, empty: empty)
        applyMove = { sources, destination in
            let current = ListHierarchy(items.wrappedValue, children: descendants)
            switch current.moving(sources, to: destination, allows: canMove) {
            case let ids?:
                items.wrappedValue = current.applying(ids, to: destination, children: children)
                let committed = ListHierarchy(items.wrappedValue, children: descendants)
                let siblings = committed.children(of: destination.collectionID)
                let end: Int? =
                    switch destination.position {
                    case .before(let anchor): siblings.firstIndex(of: anchor)
                    case .end: siblings.endIndex
                    }
                return committed.isUnique && end.map { index in index >= ids.count && siblings[(index - ids.count)..<index].elementsEqual(ids) } == true
            case nil: return false
            }
        }
    }

    // --- [BODY]

    private var highlight: Binding<Item.ID?> { highlightedID ?? $localHighlightedID }
    private var expansion: Binding<Set<Item.ID>> { expanded ?? $localExpanded }
    private var position: Binding<ScrollPosition> { viewport ?? $scrollPosition }
    private var usesNativeSelection: Bool {
        switch selection {
        case .native: true
        case .managed, .activation: false
        }
    }

    public var body: some View {
        let dataKey: SelectableListProjectionCache<Item, SelectionID>.DataKey = revision.map(SelectableListProjectionCache<Item, SelectionID>.DataKey.explicit) ?? .instance(instanceToken)
        let base = projectionCache.resolveBase(
            dataKey: dataKey, items: items, children: children, isHierarchical: isHierarchical, query: visibility.queryText, locale: locale, match: matchedRows(in:),
            eligibleKey: { item in isSelectable(item) ? item[keyPath: selectionKey] : nil })
        let viewProjection = projectionCache.resolveView(
            base: base, isHierarchical: isHierarchical, expandedSelection: expansion.wrappedValue, collapsedMatches: collapsedMatches, sectionsByItem: sectionsByItem,
            canExpand: canExpand(in:_:filtered:))
        let hierarchy = base.hierarchy
        let matches = base.matches
        let filteredIDs = base.filteredIDs
        let included = base.included
        let expanded = viewProjection.expanded
        let rows = viewProjection.rows
        let sections = viewProjection.sections
        let projected = viewProjection.projected
        let selectedIDs = selection.selectedIDs
        let disclosures = viewProjection.disclosures
        let navigable = viewProjection.navigable
        let activeID =
            highlight.wrappedValue.flatMap { id in navigable.contains(id) ? id : hierarchy.ancestors(of: id).first(where: navigable.contains) } ?? navigable.first(where: { id in
                projected.visible[id].map(selectedIDs.contains) == true
            }) ?? navigable.first
        let hovered = hoveredID.flatMap { navigable.contains($0) ? $0 : nil }
        let highlighted = isEnabled && !usesNativeSelection ? hovered ?? activeID : nil
        let preferred = usesNativeSelection ? nativeSelectedRows : Set(activeID.map { [$0] } ?? [])
        let selectedVisible = projected.representatives(of: selectedIDs, preferring: preferred)
        let selectedOccurrences = Set(selectedVisible)
        let canReorder = isEnabled && applyMove != nil && matches == nil

        let content = Group {
            switch sections.elements.first {
            case nil: emptyContent.frame(maxWidth: .infinity).padding(theme.spacing.contentPadding).selectionDisabled()
            case _?:
                ForEach(sections.elements, id: \.key) { section in
                    Section {
                        ForEach(section.value) { entry in
                            let key = projected.visible[entry.id]
                            let selected = key.map(selectedIDs.contains) == true
                            let activate: (@MainActor (NSEvent?) -> Void)? = (isEnabled && !usesNativeSelection ? key : nil).map { _ in
                                { @MainActor click in select(entry.item, in: projected.visible, click: click) }
                            }
                            let hover: (@MainActor (HoverPhase) -> Void)? = activate.map { _ in
                                { @MainActor phase in
                                    hoveredID =
                                        switch phase {
                                        case .active: entry.id
                                        case .ended: hoveredID == entry.id ? nil : hoveredID
                                        }
                                }
                            }
                            let disclosure = disclosures.contains(entry.id)
                            let interaction = CollectionRowInteraction(
                                isSelectable: key != nil, hasNativeSelection: usesNativeSelection && selectedOccurrences.contains(entry.id), rovesFocus: true, activate: activate,
                                hover: hover.map { (suppress: !appearsActive || isScrolling || isDragging, perform: $0) })
                            row(
                                entry, in: hierarchy, interaction: interaction, selected: selected, highlighted: highlighted == entry.id, focused: activeID == entry.id,
                                expanded: expanded.contains(entry.id), hasDisclosure: disclosure, filtered: included, canReorder: canReorder
                            ).id(entry.id).tag(entry.id).selectionDisabled(!isEnabled || key == nil)
                        }
                    } header: {
                        section.value.first.flatMap { row in sectionsByItem[row.root] }.flatMap { section in section.header.isEmpty ? nil : section.header }.map { header in
                            header.font(theme.typography.caption).foregroundStyle(theme.colors.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(theme.spacing.xs).background(
                                theme.colors.surface
                            ).accessibilityAddTraits(.isHeader)
                        }
                    }
                }
            }
            canReorder && rows.contains(where: { $0.parent != nil })
                ? Color.clear.frame(height: theme.spacing.lg).modifier(
                    ListDropTarget(row: nil, hierarchy: hierarchy, scope: dragScope, allows: canMove, move: { source, target in move(source, to: target, in: hierarchy) })
                ).selectionDisabled().accessibilityHidden(true) : nil
        }

        let host = Group {
            switch selection {
            case .native(let binding):
                let native = nativeSelection(binding, projected: projected)
                let primaryAction: ((Set<Item.ID>) -> Void)? = onActivate.map { activate in
                    { ids in
                        let item = isEnabled && appearsActive && ids.count == 1 ? ids.first.flatMap { projected.visible[$0] == nil ? nil : hierarchy.rows[$0]?.item } : nil
                        switch item {
                        case let item?: activate(item)
                        case nil: break
                        }
                    }
                }
                List(selection: native) { content }.focused($isFocused).contextMenu(forSelectionType: Item.ID.self, menu: { _ in EmptyView() }, primaryAction: primaryAction).correcting(
                    binding, to: selectedIDs.intersection(projected.valid)
                ).onChange(of: selectedIDs) { _, ids in onSelectionChange?(ids) }
            case .managed, .activation:
                ScrollView { LazyVStack(alignment: .leading, spacing: theme.spacing.xxs, pinnedViews: .sectionHeaders) { content }.scrollTargetLayout().padding(theme.spacing.xs) }
                    .concentricScrollIndicators().focusable(isEnabled && !navigable.isEmpty).focused($isFocused).focusEffectDisabled()
            }
        }
        let scroll = host.dragContainerSelection(selectedVisible.map { ListDragItem<Item.ID>.ID.row(dragScope, $0) }, containerNamespace: dragScope).dragContainer(
            for: ListDragItem<Item.ID>.self, in: dragScope
        ) { (ids: [ListDragItem<Item.ID>.ID]) in ids.map { ListDragItem(id: $0) } }.dragConfiguration(
            DragConfiguration(operationsWithinApp: .init(allowCopy: false, allowMove: true), operationsOutsideApp: .init(allowCopy: false))
        ).onDragSessionUpdated { session in
            isDragging = session.phase == .active
            hoveredID = isDragging ? nil : hoveredID
        }.scrollIndicators(scrollIndicators).scrollBounceBehavior(.basedOnSize).scrollPosition(position).motionAnimation(theme.motion.animation(for: .micro), value: expanded).onScrollGeometryChange(
            for: CGFloat?.self,
            of: { [maxFittedHeight] geometry in
                let height = geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
                return height.isFinite && height > 0 ? maxFittedHeight.map { min($0, height) } : nil
            }
        ) { _, height in contentHeight = height }.frame(maxHeight: maxFittedHeight.map { min($0, contentHeight ?? $0) }).onScrollTargetVisibilityChange(idType: Item.ID.self, threshold: 0.5) { ids in
            visibleRows = Set(ids)
            onVisibleItemsChange?(ids)
        }.onScrollPhaseChange { _, phase in
            isScrolling = phase != .idle
            switch phase {
            case .idle: break
            default: hoveredID = nil
            }
        }
        let reorderID = usesNativeSelection ? (selectedVisible.count == 1 ? selectedVisible.first : nil) : activeID
        let reorderSource = canReorder ? reorderID : nil
        let withNavigation = scroll.onKeyPress(keys: RovingDelta.keys, phases: [.down, .repeat]) { press in
            switch reorder(press, from: reorderSource, in: hierarchy) {
            case .handled: .handled
            case .ignored where !usesNativeSelection: navigate(press, id: activeID, in: hierarchy, expanded: expanded, filtered: included, navigable: navigable, eligible: projected.visible)
            default: .ignored
            }
        }
        let activeItem = activeID.flatMap { id in projected.visible[id] == nil ? nil : hierarchy.rows[id]?.item }
        return withNavigation.onKeyPress(keys: [.return, .space], phases: .down) { press in
            switch (isEnabled && isFocused && !usesNativeSelection, activeItem, press.modifiers.isDisjoint(with: [.command, .control, .option, .shift])) {
            case (true, let item?, true):
                switch selection {
                case .native: return .ignored
                case .activation:
                    onActivate?(item)
                    return onActivate == nil ? .ignored : .handled
                case .managed(let model):
                    switch (press.key, onActivate) {
                    case (.return, let activate?): activate(item)
                    default:
                        let modifiers: EventModifiers = press.key == .space && model.allowsMultipleSelection ? .command : []
                        _ = choose(item.id, in: projected.visible, model: model, modifiers: modifiers)
                    }
                }
                return .handled
            case (true, nil, true):
                switch activeID {
                case let id? where toggle(id, in: hierarchy, filtered: included): return .handled
                default: return .ignored
                }
            default: return .ignored
            }
        }.onKeyPress(keys: [Self.selectAllShortcut.key], phases: .down) { press in
            press.modifiers.subtracting(.capsLock) == Self.selectAllShortcut.modifiers && selectAll(in: projected.visible.values.elements, responder: NSApp.keyWindow?.firstResponder)
                ? .handled : .ignored
        }.windowShortcutPriority { event, responder in
            let shortcut = Self.selectAllShortcut
            let modifiers = EventModifiers(appKitFlags: event.modifierFlags).subtracting(.capsLock)
            return event.charactersIgnoringModifiers?.lowercased().first == shortcut.key.character && modifiers == shortcut.modifiers
                && selectAll(in: projected.visible.values.elements, responder: responder)
        }.onChange(of: projected.valid, initial: true) { _, ids in
            switch selection {
            case .managed(let model): changingSelection(model) { model.reconcile(validIDs: ids.elements) }
            case .native, .activation: break
            }
        }.onChange(of: navigable.elements) { previous, current in
            switch (!usesNativeSelection, highlight.wrappedValue) {
            case (true, let currentHighlight?) where !current.contains(currentHighlight):
                highlight.wrappedValue = RovingFocus.reconcile(in: current, current: currentHighlight, previousOrder: previous)
            default: break
            }
        }.onChange(of: filteredIDs) { collapsedMatches = [] }.correcting(highlight, to: usesNativeSelection ? highlight.wrappedValue : activeID).onChange(
            of: activeID, initial: viewport == nil || highlightedID?.wrappedValue != nil
        ) { _, next in
            hoveredID = nil
            switch usesNativeSelection ? highlightedID?.wrappedValue : next {
            case let id?: position.wrappedValue.scrollTo(id: id)
            case nil: break
            }
        }.accessibilityElement(children: .contain).environment(\.collectionRowInteraction, nil)
    }

    private func row(
        _ entry: ListHierarchy<Item>.Row, in hierarchy: ListHierarchy<Item>, interaction: CollectionRowInteraction, selected: Bool, highlighted: Bool, focused: Bool, expanded: Bool,
        hasDisclosure: Bool, filtered: Set<Item.ID>?, canReorder: Bool
    ) -> some View {
        let item = entry.item

        let content = HStack(spacing: 0) {
            switch (isHierarchical, hasDisclosure) {
            case (true, true):
                Button {
                    _ = toggle(item.id, in: hierarchy, filtered: filtered)
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.forward").font(theme.typography.caption.weight(.semibold)).foregroundStyle(theme.colors.secondary).frame(
                        width: theme.spacing.lg, height: theme.spacing.lg
                    ).contentShape(.rect)
                }.buttonStyle(.plain).focused($focusedDisclosureID, equals: item.id).focusEffectDisabled().focusVisibleRing(isFocused: focusedDisclosureID == item.id).accessibilityLabel(
                    expanded ? Text("Collapse", bundle: .module) : Text("Expand", bundle: .module))
            case (true, false): Color.clear.frame(width: theme.spacing.lg, height: 0).accessibilityHidden(true)
            case (false, _): EmptyView()
            }
            rowContent(item, selected, highlighted).environment(\.collectionRowInteraction, interaction)
            canReorder
                ? Image(systemName: "line.3.horizontal").foregroundStyle(theme.colors.secondary).frame(width: theme.spacing.lg, height: theme.spacing.lg).contentShape(.rect).draggable(
                    containerItemID: ListDragItem<Item.ID>.ID.row(dragScope, item.id), containerNamespace: dragScope
                ).accessibilityElement(children: .ignore).accessibilityLabel(Text("Reorder", bundle: .module)).accessibilityActions { moveActions(item.id, in: hierarchy) } : nil
        }.accessibilityElement(children: .contain).accessibilityAddTraits(selected ? .isSelected : []).accessibilityCustomContent(
            AccessibilityCustomContentKey("Level"), isHierarchical ? Text(entry.depth + 1, format: .number) : nil
        ).padding(.leading, CGFloat(entry.depth) * theme.spacing.lg).focusVisibleRing(isFocused: isEnabled && isFocused && !usesNativeSelection && focused).onDisappear {
            hoveredID = hoveredID == item.id ? nil : hoveredID
        }
        let drop = canReorder ? ListDropTarget(row: entry, hierarchy: hierarchy, scope: dragScope, allows: canMove, move: { source, target in move(source, to: target, in: hierarchy) }) : nil
        return Group {
            switch drop {
            case let drop?: content.modifier(drop)
            case nil: content
            }
        }
    }

    private func nativeSelection(_ binding: Binding<Set<SelectionID>>, projected: ListSelectionProjection<Item.ID, SelectionID>) -> Binding<Set<Item.ID>> {
        let keys = binding.visibleSelection(in: Set(projected.valid), visible: Set(projected.visible.values), permitsChanges: isEnabled)
        return Binding(
            get: { Set(projected.representatives(of: keys.wrappedValue, preferring: nativeSelectedRows)) },
            set: { ids, transaction in
                switch isEnabled ? ids : nil {
                case let ids?:
                    let selected = Set(ids.compactMap { projected.visible[$0] })
                    let previous = Set(projected.representatives(of: keys.wrappedValue, preferring: nativeSelectedRows))
                    let added = ids.subtracting(previous)
                    let addedKeys = Set(added.compactMap { projected.visible[$0] })
                    let preferred = ids.filter { id in added.contains(id) || projected.visible[id].map(addedKeys.contains) != true }
                    nativeSelectedRows = Set(projected.representatives(of: selected, preferring: preferred))
                    keys.transaction(transaction).wrappedValue = selected
                case nil: break
                }
            })
    }

    private func select(_ item: Item, in eligible: OrderedDictionary<Item.ID, SelectionID>, click: NSEvent?) {
        let modifiers = click.map { EventModifiers(appKitFlags: $0.modifierFlags) } ?? []
        let clicks = click?.clickCount ?? 1
        switch (isEnabled, selection) {
        case (false, _), (_, .native): break
        case (true, .activation): accept((click == nil || (appearsActive && clicks == 1)) ? .activate : .ignore, item: item, modifiers: modifiers)
        case (true, .managed(let model)):
            let result = choose(item.id, in: eligible, model: model, modifiers: modifiers, isWindowActive: appearsActive, clickCount: clicks)
            let activates = result != .ignore && (click == nil || (appearsActive && (model.allowsMultipleSelection ? result == .activate : clicks == 1)))
            accept(activates ? .activate : result, item: item, modifiers: modifiers)
        }
    }

    private func accept(_ disposition: SelectionClickDisposition, item: Item, modifiers: EventModifiers) {
        switch disposition {
        case .ignore: break
        case .select, .activate:
            highlight.wrappedValue = item.id
            isFocused = highlightedID == nil || isFocused
            let plain = modifiers.isDisjoint(with: [.shift, .command, .control, .option])
            (disposition == .activate && plain ? onActivate : nil)?(item)
        }
    }

    private static var selectAllShortcut: KeyboardShortcut { KeyboardShortcut("a") }

    private func selectAll(in keys: [SelectionID], responder: NSResponder?) -> Bool {
        let selectsText = (responder as? NSTextView)?.isSelectable == true || (responder as? any NSTextInputClient)?.hasMarkedText() == true
        switch (isEnabled && isFocused && !selectsText, selection) {
        case (true, .managed(let model)) where model.allowsMultipleSelection:
            let selected = model.selectedIDs
            changingSelection(model) { model.selectAll(in: keys) }
            return selected != model.selectedIDs
        case (true, .activation): return onSelectAll?() == true
        default: return false
        }
    }

    // --- [NAVIGATION]

    private func choose(
        _ id: Item.ID, in eligible: OrderedDictionary<Item.ID, SelectionID>, model: SelectionModel<SelectionID>, modifiers: EventModifiers, isWindowActive: Bool = true, clickCount: Int = 1
    ) -> SelectionClickDisposition {
        switch eligible.index(forKey: id) {
        case let index?:
            let anchor = selectionAnchor.flatMap { eligible.index(forKey: $0) }
            let result = changingSelection(model) { model.handleClick(at: index, in: eligible.values, anchor: anchor, modifiers: modifiers, isWindowActive: isWindowActive, clickCount: clickCount) }
            let anchorKey = model.anchorID ?? model.focusID
            let retained = selectionAnchor.flatMap { eligible[$0] == anchorKey && anchorKey != nil ? $0 : nil }
            let extends = modifiers.contains(.shift) && model.allowsMultipleSelection
            selectionAnchor =
                switch result {
                case .ignore: selectionAnchor
                case .select, .activate: (extends ? retained : nil) ?? (eligible[id] == anchorKey ? id : retained)
                }
            return result
        case nil: return .ignore
        }
    }

    private func canExpand(in hierarchy: ListHierarchy<Item>, _ id: Item.ID, filtered: Set<Item.ID>?) -> Bool {
        hierarchy.rows[id].map { row in row.isBranch && isExpandable(row.item) } == true && (filtered.map { included in hierarchy.children(of: id).contains(where: included.contains) } ?? true)
    }

    private func navigate(
        _ press: KeyPress, id: Item.ID?, in hierarchy: ListHierarchy<Item>, expanded: Set<Item.ID>, filtered: Set<Item.ID>?, navigable: OrderedSet<Item.ID>,
        eligible: OrderedDictionary<Item.ID, SelectionID>
    ) -> KeyPress.Result {
        let axes: Axis.Set = isHierarchical ? [.horizontal, .vertical] : .vertical
        let pageSize = press.key == .pageUp || press.key == .pageDown ? max(1, visibleRows.count(where: navigable.contains)) : nil
        let movement = RovingDelta.movement(for: press.key, axes: axes, layoutDirection: layoutDirection, pageSize: pageSize)
        let isExpanded = id.map { expanded.contains($0) && canExpand(in: hierarchy, $0, filtered: filtered) } == true
        let modifiers = press.modifiers.intersection([.shift, .option, .command, .control])
        let target: Item.ID?
        switch (isEnabled && isFocused, modifiers, movement, id, isExpanded) {
        case (true, [], .right, let current?, false), (true, [], .left, let current?, true): return toggle(current, in: hierarchy, filtered: filtered) ? .handled : .ignored
        case (true, [], .right, let current?, true): target = hierarchy.children(of: current).first(where: navigable.contains)
        case (true, [], .left, let current?, false): target = hierarchy.ancestors(of: current).first(where: navigable.contains)
        case (true, let modifiers, let movement?, _, _) where modifiers.isDisjoint(with: [.option, .command, .control]): target = movement.listTarget(in: navigable.elements, current: id)
        default: return .ignored
        }
        switch target {
        case let id?:
            switch selection {
            case .managed(let model): _ = choose(id, in: eligible, model: model, modifiers: modifiers)
            case .activation, .native: break
            }
            hoveredID = nil
            highlight.wrappedValue = id
            return .handled
        case nil: return .ignored
        }
    }

    private func toggle(_ id: Item.ID, in hierarchy: ListHierarchy<Item>, filtered: Set<Item.ID>?) -> Bool {
        switch (isEnabled && canExpand(in: hierarchy, id, filtered: filtered), filtered) {
        case (true, nil):
            let expanded = expansion.wrappedValue
            expansion.wrappedValue = expanded.contains(id) ? expanded.subtracting([id]) : expanded.union([id])
            return true
        case (true, _?):
            collapsedMatches = collapsedMatches.contains(id) ? collapsedMatches.subtracting([id]) : collapsedMatches.union([id])
            return true
        default: return false
        }
    }

    // --- [MOVEMENT]

    private func reorder(_ press: KeyPress, from id: Item.ID?, in hierarchy: ListHierarchy<Item>) -> KeyPress.Result {
        let direction: ListPlacementDirection? =
            switch (isFocused, press.modifiers, press.key, layoutDirection) {
            case (true, .option, .upArrow, _): .up
            case (true, .option, .downArrow, _): .down
            case (true, .option, .leftArrow, .leftToRight), (true, .option, .rightArrow, .rightToLeft): .outdent
            case (true, .option, .rightArrow, .leftToRight), (true, .option, .leftArrow, .rightToLeft): .indent
            default: nil
            }
        switch (id, direction) {
        case (let id?, let direction?):
            switch hierarchy.destination(direction, for: id) {
            case let destination? where move([id], to: destination, in: hierarchy): return .handled
            default: return .ignored
            }
        default: return .ignored
        }
    }

    private func moveActions(_ id: Item.ID, in hierarchy: ListHierarchy<Item>) -> some View {
        let choices = ListPlacementDirection.allCases.compactMap { direction in
            hierarchy.destination(direction, for: id).flatMap { destination in hierarchy.moving([id], to: destination, allows: canMove).map { _ in (direction: direction, destination: destination) } }
        }
        return ForEach(choices, id: \.direction) { choice in
            let label: Text =
                switch choice.direction {
                case .up: Text("Move Up", bundle: .module)
                case .down: Text("Move Down", bundle: .module)
                case .outdent: Text("Outdent", bundle: .module)
                case .indent: Text("Indent", bundle: .module)
                }
            Button {
                _ = move([id], to: choice.destination, in: hierarchy)
            } label: {
                label
            }
        }
    }

    private func move(_ ids: [Item.ID], to destination: ReorderDifference<Item.ID, Item.ID?>.Destination, in hierarchy: ListHierarchy<Item>) -> Bool {
        let apply = isEnabled ? applyMove : nil
        let moving = apply == nil ? nil : hierarchy.moving(ids, to: destination, allows: canMove)
        let committed =
            switch (apply, moving) {
            case (let apply?, let moving?): apply(moving, destination)
            default: false
            }
        switch (committed, destination.collectionID) {
        case (true, let parent?) where canExpand(in: hierarchy, parent, filtered: nil): _ = expansion.wrappedValue.insert(parent)
        default: break
        }
        return committed
    }

    @discardableResult private func changingSelection<Result>(_ selectionModel: SelectionModel<SelectionID>, _ change: () -> Result) -> Result {
        let previous = selectionModel.selectedIDs
        let result = change()
        let updated = selectionModel.selectedIDs
        (previous == updated ? nil : onSelectionChange)?(updated)
        return result
    }

    // --- [FILTERING]

    private func matchedRows(in hierarchy: ListHierarchy<Item>) -> [ListHierarchy<Item>.Row]? {
        switch visibility {
        case .all: return nil
        case .filtered(let visible): return visible.uniqued(on: \.id).compactMap { item in hierarchy.rows[item.id] }
        case .ranked(let query, let candidate):
            let matcher = SearchMatcher(query, locale: locale)
            return matcher.isEmpty ? nil : matcher.ranked(Array(hierarchy.rows.values)) { row in candidate(row.item) }
        }
    }
}
