internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct OutlineRows<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct Branch: View {
        let rows: OutlineRows
        let item: Item
        @State private var isOpen = true

        var body: some View {
            let isFiltered = rows.shown != nil
            DisclosureGroup(isExpanded: isFiltered ? $isOpen : rows.$expanded[contains: item.id]) {
                rows
            } label: {
                rows.row(item).springLoadingBehavior(.enabled).reorderItem(item.id)
            }.onChange(of: isFiltered) { isOpen = true }
        }
    }

    private var items: [Item]
    private let children: KeyPath<Item, [Item]?>
    private var parent: Item.ID?
    private let shown: Set<Item.ID>?
    private let roots: [Item]
    private let onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)?
    private let row: (Item) -> Row
    @Binding private var expanded: Set<Item.ID>

    public init(
        _ items: [Item], children: KeyPath<Item, [Item]?>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>? = nil,
        onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)? = nil, @ContentBuilder row: @escaping (Item) -> Row
    ) {
        self.items = items
        self.children = children
        self.shown = shown
        self.roots = items
        self.onMove = shown == nil ? onMove : nil
        self.row = row
        _expanded = expanded
    }

    public var body: some View {
        let visible: [Item] = shown.map { shown in items.filter { shown.contains($0.id) } } ?? items
        let move: ((IndexSet, Int) -> Void)? = onMove == nil ? nil : { sources, target in arrange(sources, target) }
        let steps: (Item.ID) -> [ReorderStep<Item.ID, Item.ID?>] = { id in onMove == nil ? [] : Outline(roots) { item in item[keyPath: children] }.steps(for: id) }
        ForEach(visible) { item in
            switch item[keyPath: children] {
            case let nested?: Branch(rows: branch(nested, of: item.id), item: item)
            case nil: row(item).reorderItem(item.id)
            }
        }.onMove(perform: move).reorders(steps: steps) { ids, destination in onMove?(ids, destination) }
    }

    private func branch(_ items: [Item], of parent: Item.ID) -> Self {
        var rows = self
        (rows.items, rows.parent) = (items, parent)
        return rows
    }

    private func arrange(_ sources: IndexSet, _ target: Int) {
        let moved = sources.map { items[$0].id }
        let anchor = items.indices.dropFirst(target).first { !sources.contains($0) }
        onMove?(moved, .init(position: anchor.map { .before(items[$0].id) } ?? .end, collectionID: parent))
    }
}
