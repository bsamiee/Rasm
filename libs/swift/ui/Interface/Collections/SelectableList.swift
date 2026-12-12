internal import Algorithms
internal import AppKit
internal import Foundation
internal import OrderedCollections
public import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum ListSelection<ID: Hashable & Sendable>: Sendable {
    case managed(SelectionModel<ID>)
    case activation(selected: Set<ID> = [])

    @MainActor var selectedIDs: Set<ID> {
        switch self {
        case .managed(let model): model.selectedIDs
        case .activation(let ids): ids
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SelectionModel {
    func moveListFocus(_ delta: RovingDelta, in eligibleIDs: [ID], current: ID?, modifiers: EventModifiers = []) -> ID? {
        delta.listTarget(in: eligibleIDs, current: current).map { next in
            _ = handleClick(on: next, in: eligibleIDs, modifiers: modifiers.intersection(.shift))
            return next
        }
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
    @Environment(\.isEnabled) private var environmentEnabled

    public init(
        _ title: Text, subtitle: Text? = nil, isSelected: Bool = false, isHighlighted: Bool = false, isEnabled: Bool = true, @ContentBuilder leading: () -> Leading = { EmptyView() },
        @ContentBuilder trailing: () -> Trailing = { EmptyView() }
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
        let enabled = isEnabled && environmentEnabled
        let wash: Palette.InteractionWash? =
            switch (isSelected, isHighlighted && enabled) {
            case (true, _): .selected
            case (false, true): .hover
            case (false, false): nil
            }

        HStack(spacing: theme.spacing.item) {
            leading
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                title.font(theme.typography.body).foregroundStyle(enabled ? theme.colors.primary : theme.colors.disabled).lineLimit(1)
                subtitle?.font(theme.typography.caption).foregroundStyle(enabled ? theme.colors.secondary : theme.colors.disabled).lineLimit(1)
            }
            Spacer(minLength: theme.spacing.sm)
            trailing
        }.padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).frame(maxWidth: .infinity, alignment: .leading).background {
            wash.map { role in shape.fill(theme.colors[role]).opacity(appearsActive ? 1 : 0.65) }
        }.selectionCue(isSelected, in: shape).contentShape(.rect).accessibilityElement(children: .contain).accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

public struct SelectableList<Item: Identifiable & Sendable, RowContent: View, EmptyContent: View>: View where Item.ID: Hashable & Sendable {
    // --- [TYPES]

    private enum Visibility {
        case all
        case filtered([Item])
        case ranked(query: String, candidate: (Item) -> SearchableCandidate?)
    }

    // --- [STATE]

    private let hierarchy: ListHierarchy<Item>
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
    private let selection: ListSelection<Item.ID>
    private let onActivate: (@MainActor (Item) -> Void)?
    private let onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)?
    private let onVisibleItemsChange: (@MainActor ([Item.ID]) -> Void)?
    private let canMove: (Item, Item.ID?, Item.ID?) -> Bool
    private var applyMove: (@MainActor ([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> ReorderDifference<Item.ID, Item.ID?>.Destination?)?
    private let rowContent: (Item, Bool, Bool) -> RowContent
    private let emptyContent: EmptyContent

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    @FocusState private var isFocused: Bool
    @State private var localHighlightedID: Item.ID?
    @State private var localExpanded: Set<Item.ID> = []
    @State private var collapsedMatches: Set<Item.ID> = []
    @State private var hoveredID: Item.ID?
    @State private var visibleCount = 0
    @State private var isScrolling = false
    @State private var isDragging = false
    @State private var contentHeight: CGFloat?
    @State private var scrollPosition = ScrollPosition(idType: Item.ID.self)
    @State private var activeModifiers: EventModifiers = []
    @State private var dragScope = UUID()

    public init(
        _ items: [Item], selection: ListSelection<Item.ID>, children: ((Item) -> [Item]?)? = nil, expanded: Binding<Set<Item.ID>>? = nil, visibleItems: [Item]? = nil, query: String = "",
        candidate: ((Item) -> SearchableCandidate?)? = nil, isSelectable: @escaping (Item) -> Bool = { _ in true }, isExpandable: @escaping (Item) -> Bool = { _ in true },
        scrollIndicators: ScrollIndicatorVisibility = .automatic, maxFittedHeight: CGFloat? = nil, highlightedID: Binding<Item.ID?>? = nil, viewport: Binding<ScrollPosition>? = nil,
        sectionsByItem: [Item.ID: SectionConfiguration] = [:], onActivate: (@MainActor (Item) -> Void)? = nil, onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)? = nil,
        onVisibleItemsChange: (@MainActor ([Item.ID]) -> Void)? = nil, canMove: @escaping (Item, Item.ID?, Item.ID?) -> Bool = { _, _, _ in true },
        onMove: (@MainActor ([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)? = nil,
        @ContentBuilder row: @escaping (Item, _ isSelected: Bool, _ isHighlighted: Bool) -> RowContent, @ContentBuilder empty: () -> EmptyContent = { ContentUnavailableView.search }
    ) {
        hierarchy = ListHierarchy(items, children: children)
        isHierarchical = children != nil
        self.expanded = expanded
        self.selection = selection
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
        self.onSelectionChange = onSelectionChange
        self.onVisibleItemsChange = onVisibleItemsChange
        self.canMove = canMove
        applyMove = onMove.map { callback in
            { @MainActor (ids: [Item.ID], destination: ReorderDifference<Item.ID, Item.ID?>.Destination) -> ReorderDifference<Item.ID, Item.ID?>.Destination? in
                callback(ids, destination)
                return destination
            }
        }
        self.rowContent = row
        self.emptyContent = empty()
    }

    public init(
        _ items: Binding<[Item]>, selection: ListSelection<Item.ID>, children: WritableKeyPath<Item, [Item]?>? = nil, expanded: Binding<Set<Item.ID>>? = nil,
        isSelectable: @escaping (Item) -> Bool = { _ in true }, isExpandable: @escaping (Item) -> Bool = { _ in true }, highlightedID: Binding<Item.ID?>? = nil,
        viewport: Binding<ScrollPosition>? = nil, canMove: @escaping (Item, Item.ID?, Item.ID?) -> Bool = { _, _, _ in true }, onActivate: (@MainActor (Item) -> Void)? = nil,
        onSelectionChange: (@MainActor (Set<Item.ID>) -> Void)? = nil, @ContentBuilder row: @escaping (Item, _ isSelected: Bool, _ isHighlighted: Bool) -> RowContent,
        @ContentBuilder empty: () -> EmptyContent = { ContentUnavailableView.search }
    ) {
        let descendants: ((Item) -> [Item]?)? = children.map { path in { $0[keyPath: path] } }
        self.init(
            items.wrappedValue, selection: selection, children: descendants, expanded: expanded, isSelectable: isSelectable, isExpandable: isExpandable, highlightedID: highlightedID,
            viewport: viewport, onActivate: onActivate, onSelectionChange: onSelectionChange, canMove: canMove, row: row, empty: empty)
        applyMove = { sources, destination in
            let current = ListHierarchy(items.wrappedValue, children: descendants)
            switch current.moving(sources, to: destination, allows: canMove) {
            case let ids?:
                items.wrappedValue = current.applying(ids, to: destination, children: children)
                return destination
            case nil: return nil
            }
        }
    }

    // --- [BODY]

    private var highlight: Binding<Item.ID?> { highlightedID ?? $localHighlightedID }
    private var expansion: Binding<Set<Item.ID>> { expanded ?? $localExpanded }
    private var position: Binding<ScrollPosition> { viewport ?? $scrollPosition }

    public var body: some View {
        let matches = matchedRows()
        let filteredIDs = isHierarchical ? matches.map { matches in Set(matches.map(\.id)) } : nil
        let included = filteredIDs.map(hierarchy.includingAncestors)
        let expanded = included.map { matches in matches.subtracting(collapsedMatches) } ?? expansion.wrappedValue
        let rows = isHierarchical || matches == nil ? hierarchy.visible(expanded: expanded, including: included) : matches ?? []
        let sections = OrderedDictionary(grouping: rows) { row in sectionsByItem[row.root]?.id }
        let shown = sections.values.joined()
        let selectableIDs = Set(hierarchy.rows.values.lazy.filter { row in isSelectable(row.item) }.map(\.id))
        let eligible = OrderedDictionary(uniqueKeysWithValues: shown.lazy.filter { row in selectableIDs.contains(row.id) }.map { row in (row.id, row.item) })
        let orderedIDs = eligible.keys.elements
        let navigable = OrderedSet(shown.lazy.filter { row in eligible[row.id] != nil || canExpand(row.id, filtered: included) }.map(\.id))
        let activeID =
            highlight.wrappedValue.flatMap { id in navigable.contains(id) ? id : hierarchy.ancestors(of: id).first(where: navigable.contains) } ?? navigable.first(
                where: selection.selectedIDs.contains) ?? navigable.first
        let canReorder = isEnabled && applyMove != nil && matches == nil

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.spacing.xxs, pinnedViews: .sectionHeaders) {
                switch sections.elements.first {
                case nil: emptyContent.frame(maxWidth: .infinity).padding(theme.spacing.contentPadding)
                case _?:
                    ForEach(sections.elements, id: \.key) { section in
                        Section {
                            ForEach(section.value) { entry in
                                row(entry, activeID: activeID, eligible: orderedIDs, enabled: eligible[entry.id] != nil, expanded: expanded, filtered: included, canReorder: canReorder)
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
            }.dragContainerSelection(orderedIDs.filter(selection.selectedIDs.contains).map { ListDragItem<Item.ID>.ID.row(dragScope, $0) }).dragContainer(for: ListDragItem<Item.ID>.self) {
                (ids: [ListDragItem<Item.ID>.ID]) in ids.map { ListDragItem(id: $0) }
            }.dragConfiguration(DragConfiguration(operationsWithinApp: .init(allowCopy: false, allowMove: true), operationsOutsideApp: .init(allowCopy: false))).onDragSessionUpdated { session in
                isDragging = session.phase == .active
                hoveredID = isDragging ? nil : hoveredID
            }.scrollTargetLayout().motionAnimation(theme.motion.animation(for: .micro), value: expanded).padding(theme.spacing.xs).onGeometryChange(for: CGFloat?.self) { [maxFittedHeight] proxy in
                maxFittedHeight.map { min($0, proxy.size.height) }
            } action: { height in
                contentHeight = height
            }
        }.scrollIndicators(scrollIndicators).scrollBounceBehavior(.basedOnSize).scrollPosition(position).frame(maxHeight: contentHeight ?? maxFittedHeight).onScrollTargetVisibilityChange(
            idType: Item.ID.self, threshold: 0.5
        ) { ids in
            visibleCount = ids.count
            onVisibleItemsChange?(ids)
        }.onScrollPhaseChange { _, phase in
            isScrolling = phase != .idle
            switch phase {
            case .idle: break
            default: hoveredID = nil
            }
        }.focusable(isEnabled && !navigable.isEmpty).focused($isFocused).focusEffectDisabled().onModifierKeysChanged { _, updated in activeModifiers = updated }.onRovingMoveCommand(
            axes: isHierarchical ? [.horizontal, .vertical] : .vertical
        ) { delta in
            let movement: RovingDelta =
                switch delta {
                case .pageUp(let fallback): .pageUp(visibleCount > 0 ? visibleCount : fallback)
                case .pageDown(let fallback): .pageDown(visibleCount > 0 ? visibleCount : fallback)
                default: delta
                }
            switch (activeModifiers, movement) {
            case ([], .left), ([], .right): return activeID.map { navigate(movement, id: $0, expanded: expanded, filtered: included, navigable: navigable, eligible: orderedIDs) } ?? false
            default:
                let target = activeModifiers.isDisjoint(with: [.option, .command, .control]) ? movement.listTarget(in: navigable.elements, current: activeID) : nil
                return target.map { focus($0, selectingIn: orderedIDs, eligible: eligible[$0] != nil, modifiers: activeModifiers) } ?? false
            }
        }.onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            let direction: ListPlacementDirection? =
                switch (press.key, layoutDirection) {
                case (.upArrow, _): .up
                case (.downArrow, _): .down
                case (.leftArrow, .leftToRight), (.rightArrow, .rightToLeft): .outdent
                case (.rightArrow, .leftToRight), (.leftArrow, .rightToLeft): .indent
                default: nil
                }
            let handled =
                (canReorder && isFocused && press.modifiers == .option ? activeID : nil).flatMap { id in direction.flatMap { hierarchy.destination($0, for: id) }.map { move([id], to: $0) } } ?? false
            return handled ? .handled : .ignored
        }.onKeyPress(keys: [.return, .space], phases: .down) { press in
            switch (isEnabled && isFocused, activeID.flatMap { eligible[$0] }, press.key) {
            case (true, let item?, .return), (true, let item?, .space):
                switch selection {
                case .activation: onActivate?(item)
                case .managed(let model):
                    switch (press.key, onActivate) {
                    case (.return, let activate?): activate(item)
                    default:
                        let modifiers: EventModifiers = press.key == .space && model.allowsMultipleSelection ? .command : []
                        changingSelection(model) { model.handleClick(on: item.id, in: orderedIDs, modifiers: modifiers) }
                    }
                }
                return .handled
            case (true, nil, .return), (true, nil, .space): return activeID.map { toggle($0, filtered: included) } == true ? .handled : .ignored
            default: return .ignored
            }
        }.onKeyPress(characters: .init(charactersIn: "aA"), phases: .down) { press in
            switch (selection, isEnabled && isFocused, press.modifiers) {
            case (.managed(let model), true, .command) where model.allowsMultipleSelection:
                changingSelection(model) { model.selectAll(in: orderedIDs) }
                return .handled
            default: return .ignored
            }
        }.onChange(of: selectableIDs, initial: true) { _, ids in
            switch selection {
            case .managed(let model): changingSelection(model) { model.reconcile(validIDs: ids) }
            case .activation: break
            }
        }.onChange(of: filteredIDs) { collapsedMatches = [] }.onChange(of: navigable, initial: true) { highlight.wrappedValue = activeID }.onChange(
            of: activeID, initial: viewport == nil || highlightedID?.wrappedValue != nil
        ) { _, next in
            hoveredID = nil
            next.map { position.wrappedValue.scrollTo(id: $0) }
        }.accessibilityElement(children: .contain)
    }

    private func row(_ entry: ListHierarchy<Item>.Row, activeID: Item.ID?, eligible: [Item.ID], enabled: Bool, expanded: Set<Item.ID>, filtered: Set<Item.ID>?, canReorder: Bool) -> some View {
        let item = entry.item
        let selected = selection.selectedIDs.contains(item.id)
        let isExpanded = expanded.contains(item.id)
        let hasDisclosure = canExpand(item.id, filtered: filtered)
        let highlighted = (enabled || hasDisclosure) && (hoveredID ?? activeID) == item.id
        let disclosureLabel = isExpanded ? Text("Collapse", bundle: .module) : Text("Expand", bundle: .module)

        let content = HStack(spacing: 0) {
            switch (isHierarchical, hasDisclosure) {
            case (true, true):
                Button {
                    _ = toggle(item.id, filtered: filtered)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.forward").font(theme.typography.caption.weight(.semibold)).foregroundStyle(theme.colors.secondary).frame(
                        width: theme.spacing.lg, height: theme.spacing.lg
                    ).contentShape(.rect)
                }.buttonStyle(.plain).focusable(false).accessibilityLabel(disclosureLabel)
            case (true, false): Color.clear.frame(width: theme.spacing.lg, height: 0).accessibilityHidden(true)
            case (false, _): EmptyView()
            }
            rowContent(item, selected, highlighted).contentShape(.rect).onTapGesture {
                let click = NSApplication.shared.currentEvent.flatMap { event in event.type == .leftMouseUp || event.type == .leftMouseDown ? event : nil }
                select(item, in: eligible, click: click)
            }.accessibilityElement(children: .contain).accessibilityAddTraits(.isButton).accessibilityAddTraits(selected ? .isSelected : []).accessibilityAction {
                select(item, in: eligible, click: nil)
            }.accessibilityActions {
                hasDisclosure ? Button(action: { _ = toggle(item.id, filtered: filtered) }, label: { disclosureLabel }) : nil
                canReorder ? moveActions(item.id) : nil
            }.accessibilityCustomContent(AccessibilityCustomContentKey("Level"), isHierarchical ? Text(entry.depth + 1, format: .number) : nil)
        }.padding(.leading, CGFloat(entry.depth) * theme.spacing.lg).focusVisibleRing(isFocused: isFocused && activeID == item.id).onRestFilteredHover(
            suppress: !isEnabled || (!enabled && !hasDisclosure) || !appearsActive || isScrolling || isDragging
        ) { phase in
            hoveredID =
                switch phase {
                case .active: item.id
                case .ended: hoveredID == item.id ? nil : hoveredID
                }
        }.onDisappear { hoveredID = hoveredID == item.id ? nil : hoveredID }
        let drop = canReorder ? ListDropTarget(row: entry, hierarchy: hierarchy, scope: dragScope, allows: canMove, move: { sources, destination in move(sources, to: destination) }) : nil
        return Group {
            switch drop {
            case let drop?: content.modifier(drop)
            case nil: content
            }
        }
    }

    private func select(_ item: Item, in eligible: [Item.ID], click: NSEvent?) {
        let modifiers = click.map { EventModifiers(appKitFlags: $0.modifierFlags) } ?? []
        let clicks = click?.clickCount ?? 1
        let disposition: SelectionClickDisposition
        switch (isEnabled && eligible.contains(item.id), selection) {
        case (false, _): disposition = .ignore
        case (true, .activation): disposition = click == nil || (appearsActive && clicks == 1) ? .activate : .ignore
        case (true, .managed(let model)):
            let result = changingSelection(model) { model.handleClick(on: item.id, in: eligible, modifiers: modifiers, isWindowActive: appearsActive, clickCount: clicks) }
            let activates = result != .ignore && (click == nil || (appearsActive && (model.allowsMultipleSelection ? result == .activate : clicks == 1)))
            disposition = activates ? .activate : result == .ignore ? .ignore : .select
        }
        switch disposition {
        case .ignore: break
        case .select, .activate:
            highlight.wrappedValue = item.id
            isFocused = highlightedID == nil || isFocused
            let plain = modifiers.isDisjoint(with: [.shift, .command, .control, .option])
            (disposition == .activate && plain ? onActivate : nil)?(item)
        }
    }

    // --- [NAVIGATION]

    private func focus(_ id: Item.ID, selectingIn eligibleIDs: [Item.ID], eligible: Bool, modifiers: EventModifiers = []) -> Bool {
        switch selection {
        case .managed(let model) where eligible: changingSelection(model) { model.handleClick(on: id, in: eligibleIDs, modifiers: modifiers.intersection(.shift)) }
        case .managed, .activation: break
        }
        hoveredID = nil
        highlight.wrappedValue = id
        return true
    }

    private func canExpand(_ id: Item.ID, filtered: Set<Item.ID>?) -> Bool {
        hierarchy.rows[id].map { row in row.isBranch && isExpandable(row.item) } == true && (filtered.map { included in hierarchy.children(of: id).contains(where: included.contains) } ?? true)
    }

    private func navigate(_ direction: RovingDelta, id: Item.ID, expanded: Set<Item.ID>, filtered: Set<Item.ID>?, navigable: OrderedSet<Item.ID>, eligible: [Item.ID]) -> Bool {
        let isExpanded = expanded.contains(id) && canExpand(id, filtered: filtered)
        switch (direction, isExpanded) {
        case (.right, false), (.left, true): return toggle(id, filtered: filtered)
        case (.right, true): return hierarchy.children(of: id).first(where: navigable.contains).map { focus($0, selectingIn: eligible, eligible: eligible.contains($0)) } ?? false
        case (.left, false): return hierarchy.ancestors(of: id).first(where: navigable.contains).map { focus($0, selectingIn: eligible, eligible: eligible.contains($0)) } ?? false
        default: return false
        }
    }

    private func toggle(_ id: Item.ID, filtered: Set<Item.ID>?) -> Bool {
        switch (canExpand(id, filtered: filtered), filtered) {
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

    private func moveActions(_ id: Item.ID) -> some View {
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
                _ = move([id], to: choice.destination)
            } label: {
                label
            }
        }
    }

    private func move(_ ids: [Item.ID], to destination: ReorderDifference<Item.ID, Item.ID?>.Destination) -> Bool {
        let committed = (isEnabled ? applyMove : nil).flatMap { apply in hierarchy.moving(ids, to: destination, allows: canMove).flatMap { apply($0, destination) } }
        switch committed?.collectionID {
        case let parent? where canExpand(parent, filtered: nil): _ = expansion.wrappedValue.insert(parent)
        default: break
        }
        return committed != nil
    }

    @discardableResult private func changingSelection<Result>(_ selectionModel: SelectionModel<Item.ID>, _ change: () -> Result) -> Result {
        let previous = selectionModel.selectedIDs
        let result = change()
        let updated = selectionModel.selectedIDs
        (previous == updated ? nil : onSelectionChange)?(updated)
        return result
    }

    // --- [FILTERING]

    private func matchedRows() -> [ListHierarchy<Item>.Row]? {
        switch visibility {
        case .all: return nil
        case .filtered(let visible):
            return visible.uniqued(on: \.id).compactMap { item in
                hierarchy.rows[item.id].map { row in ListHierarchy<Item>.Row(item: item, parent: row.parent, root: row.root, depth: row.depth, isBranch: row.isBranch) }
            }
        case .ranked(let query, let candidate):
            let matcher = SearchMatcher(query, locale: locale)
            return matcher.isEmpty ? nil : matcher.ranked(Array(hierarchy.rows.values)) { row in candidate(row.item) }
        }
    }
}
