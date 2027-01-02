internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct OutlineRow<Label: View, Content: View>: View {
    private let isExpanded: Binding<Bool>?
    private let content: Content?
    private let label: Label

    @Environment(\.reservesDisclosure) private var reservesDisclosure
    @State private var isOpen = false

    public init(isExpanded: Binding<Bool>? = nil, @ContentBuilder content: () -> Content? = { EmptyView?.none }, @ContentBuilder label: () -> Label) {
        (self.isExpanded, self.content, self.label) = (isExpanded, content(), label())
    }

    public var body: some View {
        switch content {
        case let content?:
            DisclosureGroup(isExpanded: isExpanded ?? $isOpen) {
                content
            } label: {
                label
            }
        case nil: label.frame(maxWidth: .infinity, alignment: .leading).disclosureInset(reservesDisclosure ?? true)
        }
    }
}

public struct OutlineRows<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct Level: View {
        let root: OutlineRows
        let parent: Item.ID?

        var body: some View {
            let siblings = root.outline.children(of: parent)
            let move: ((IndexSet, Int) -> Void)? = root.onMove.map { perform in
                { sources, target in
                    let anchor = siblings.indices.dropFirst(max(0, target)).first { !sources.contains($0) }.map { siblings[$0] }
                    perform(sources.filter(siblings.indices.contains).map { siblings[$0] }, .init(position: anchor.map { .before($0) } ?? .end, collectionID: parent))
                }
            }
            ForEach(siblings.compactMap { id in root.shown?.contains(id) == false ? nil : root.outline[id] }) { Entry(root: root, row: $0) }.onMove(perform: move)
        }
    }

    private struct Entry: View {
        let root: OutlineRows
        let row: Outline<Item>.Row

        @State private var isOpen = true

        var body: some View {
            let isFiltered = root.shown != nil
            OutlineRow(isExpanded: isFiltered ? $isOpen : root.$expanded[contains: row.id]) {
                row.isBranch ? Level(root: root, parent: row.id) : nil
            } label: {
                root.row(row.item).springLoadingBehavior(row.isBranch ? .enabled : .automatic).reorderItem(row.id)
            }.onChange(of: isFiltered) { isOpen = true }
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
