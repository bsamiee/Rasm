internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct OutlineRows<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct Branch: View {
        let rows: OutlineRows
        let label: Row
        let id: Item.ID
        let isFiltered: Bool
        @Binding var isExpanded: Bool
        @State private var isOpen = true

        var body: some View {
            DisclosureGroup(isExpanded: isFiltered ? $isOpen : $isExpanded) {
                rows
            } label: {
                label.springLoadingBehavior(.enabled).reorderItem(id)
            }.onChange(of: isFiltered) { isOpen = true }
        }
    }

    private let items: [Item]
    private let children: KeyPath<Item, [Item]?>
    private let parent: Item.ID?
    private let shown: Set<Item.ID>?
    private let roots: [Item]
    private let onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)?
    private let row: (Item) -> Row
    @Binding private var expanded: Set<Item.ID>

    public init(
        _ items: [Item], children: KeyPath<Item, [Item]?>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>? = nil,
        onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)? = nil, @ContentBuilder row: @escaping (Item) -> Row
    ) { self.init(items, of: nil, in: items, children: children, expanded: expanded, showing: shown, onMove: onMove, row: row) }

    private init(
        _ items: [Item], of parent: Item.ID?, in roots: [Item], children: KeyPath<Item, [Item]?>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>?,
        onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)?, row: @escaping (Item) -> Row
    ) {
        self.items = shown.map { shown in items.filter { shown.contains($0.id) } } ?? items
        self.children = children
        self.parent = parent
        self.shown = shown
        self.roots = roots
        self.onMove = onMove
        self.row = row
        _expanded = expanded
    }

    public var body: some View {
        let arranges: ((IndexSet, Int) -> Void)? = onMove == nil || shown != nil ? nil : { sources, target in arrange(sources, target) }
        ForEach(items) { item in
            switch item[keyPath: children] {
            case let nested?:
                Branch(
                    rows: Self(nested, of: item.id, in: roots, children: children, expanded: $expanded, showing: shown, onMove: onMove, row: row), label: row(item), id: item.id,
                    isFiltered: shown != nil, isExpanded: $expanded[contains: item.id])
            case nil: row(item).reorderItem(item.id)
            }
        }.onMove(perform: arranges).reorders(
            steps: { (id: Item.ID) in onMove == nil ? [] : Outline(roots) { item in item[keyPath: children] }.steps(for: id) }, move: { ids, destination in onMove?(ids, destination) })
    }

    private func arrange(_ sources: IndexSet, _ target: Int) {
        let moved = sources.map { items[$0].id }
        let anchor = items.dropFirst(target).first { !moved.contains($0.id) }
        onMove?(moved, ReorderDifference<Item.ID, Item.ID?>.Destination(position: anchor.map { .before($0.id) } ?? .end, collectionID: parent))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set {
    public subscript(contains member: Element) -> Bool {
        get { contains(member) }
        set { formSymmetricDifference(contains(member) == newValue ? [] : [member]) }
    }
}
