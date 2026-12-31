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

    private let outline: Outline<Item>
    private var parent: Item.ID?
    private let shown: Set<Item.ID>?
    private let onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)?
    private let row: (Item) -> Row

    @Binding private var expanded: Set<Item.ID>

    @State private var present: [Item.ID] = []

    public init(
        _ items: [Item], children: KeyPath<Item, [Item]?>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>? = nil,
        onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)? = nil, @ContentBuilder row: @escaping (Item) -> Row
    ) {
        outline = Outline(items) { item in item[keyPath: children] }
        self.shown = shown.map(outline.includingAncestors(of:))
        self.onMove = shown == nil && outline.isComplete ? onMove : nil
        self.row = row
        _expanded = expanded
    }

    public var body: some View {
        let siblings = outline.children(of: parent)
        let visible = siblings.compactMap { id in shown?.contains(id) == false ? nil : outline[id] }
        let move: ((IndexSet, Int) -> Void)? = onMove == nil ? nil : { sources, target in arrange(sources, target, among: siblings) }
        ForEach(visible) { entry in
            entry.isBranch ? Branch(rows: branch(of: entry.id), item: entry.item) : nil
            entry.isBranch ? nil : row(entry.item).reorderItem(entry.id)
        }.onMove(perform: move).reorders(steps: { id in onMove == nil ? [] : outline.steps(for: id) }, move: { ids, destination in onMove?(ids, destination) }).onChange(of: siblings, initial: true) {
            present = siblings
        }
    }

    private func branch(of parent: Item.ID) -> Self {
        var rows = self
        rows.parent = parent
        return rows
    }

    private func arrange(_ sources: IndexSet, _ target: Int, among siblings: [Item.ID]) {
        let moved = sources.filter(siblings.indices.contains).map { siblings[$0] }
        let anchor = siblings.indices.dropFirst(target).first { !sources.contains($0) }.map { siblings[$0] }
        let isPresent = moved.count == sources.count && target <= siblings.count && Set(present).isSuperset(of: moved + [anchor].compactMap(\.self))
        let deliver = isPresent ? onMove : nil
        deliver?(moved, .init(position: anchor.map { .before($0) } ?? .end, collectionID: parent))
    }
}
