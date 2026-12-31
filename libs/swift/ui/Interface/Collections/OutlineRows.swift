internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct OutlineRows<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct Level: View {
        let root: OutlineRows
        let parent: Outline<Item>.Row?

        @State private var isOpen = true
        @State private var present: [Item.ID] = []

        var body: some View {
            switch parent {
            case let entry?:
                let isFiltered = root.shown != nil
                DisclosureGroup(isExpanded: isFiltered ? $isOpen : root.$expanded[contains: entry.id]) {
                    rows(entry.children ?? [])
                } label: {
                    root.row(entry.item).springLoadingBehavior(.enabled).reorderItem(entry.id)
                }.onChange(of: isFiltered) { isOpen = true }
            case nil: rows(root.outline.children(of: nil))
            }
        }

        private func rows(_ siblings: [Item.ID]) -> some View {
            let visible = siblings.compactMap { id in root.shown?.contains(id) == false ? nil : root.outline[id] }
            let move: ((IndexSet, Int) -> Void)? = root.onMove.map { perform in
                { sources, target in
                    let moved = sources.filter(siblings.indices.contains).map { siblings[$0] }
                    let anchor = siblings.indices.dropFirst(max(0, target)).first { !sources.contains($0) }.map { siblings[$0] }
                    let current = !sources.isEmpty && moved.count == sources.count && (0...siblings.count).contains(target) && present == siblings
                    (current ? perform : nil)?(moved, .init(position: anchor.map { .before($0) } ?? .end, collectionID: parent?.id))
                }
            }
            return ForEach(visible) { entry in
                switch entry.children {
                case .some: Level(root: root, parent: entry)
                case nil: root.row(entry.item).reorderItem(entry.id)
                }
            }.onMove(perform: move).onChange(of: root.onMove == nil ? [] : siblings, initial: true) { _, current in present = current }.onDisappear { present = [] }
        }
    }

    private let outline: Outline<Item>
    private let shown: Set<Item.ID>?
    private let onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)?
    private let row: (Item) -> Row

    @Binding private var expanded: Set<Item.ID>

    public init(
        _ items: [Item], children: KeyPath<Item, [Item]?>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>? = nil,
        onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)? = nil, @ContentBuilder row: @escaping (Item) -> Row
    ) { self.init(Outline(items, children: { item in item[keyPath: children] }), expanded: expanded, showing: shown, onMove: onMove, row: row) }

    public init(
        _ outline: Outline<Item>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>? = nil, onMove: (([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Void)? = nil,
        @ContentBuilder row: @escaping (Item) -> Row
    ) {
        self.outline = outline
        self.shown = shown.map(outline.includingAncestors(of:))
        self.onMove = shown == nil && outline.isComplete ? onMove : nil
        self.row = row
        _expanded = expanded
    }

    public var body: some View { Level(root: self, parent: nil).reorders(steps: { id in onMove == nil ? [] : outline.steps(for: id) }, move: { ids, destination in onMove?(ids, destination) }) }
}
