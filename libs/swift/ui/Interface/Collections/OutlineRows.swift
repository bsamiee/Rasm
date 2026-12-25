public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct OutlineRows<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct Branch: View {
        let rows: OutlineRows
        let label: Row
        let isFiltered: Bool
        @Binding var isExpanded: Bool
        @State private var isOpen = true

        var body: some View {
            DisclosureGroup(isExpanded: isFiltered ? $isOpen : $isExpanded) {
                rows
            } label: {
                label.springLoadingBehavior(.enabled)
            }.onChange(of: isFiltered) { isOpen = true }
        }
    }

    private let items: [Item]
    private let children: KeyPath<Item, [Item]?>
    private let parent: Item.ID?
    private let shown: Set<Item.ID>?
    private let row: (Item) -> Row
    @Binding private var expanded: Set<Item.ID>

    public init(_ items: [Item], children: KeyPath<Item, [Item]?>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>? = nil, @ContentBuilder row: @escaping (Item) -> Row) {
        self.init(items, of: nil, children: children, expanded: expanded, showing: shown, row: row)
    }

    private init(_ items: [Item], of parent: Item.ID?, children: KeyPath<Item, [Item]?>, expanded: Binding<Set<Item.ID>>, showing shown: Set<Item.ID>?, row: @escaping (Item) -> Row) {
        self.items = shown.map { shown in items.filter { shown.contains($0.id) } } ?? items
        self.children = children
        self.parent = parent
        self.shown = shown
        self.row = row
        _expanded = expanded
    }

    public var body: some View {
        ForEach(items) { item in
            switch item[keyPath: children] {
            case let nested?:
                Branch(
                    rows: Self(nested, of: item.id, children: children, expanded: $expanded, showing: shown, row: row), label: row(item), isFiltered: shown != nil,
                    isExpanded: $expanded[contains: item.id])
            case nil: row(item)
            }
        }.reorderable(collectionID: parent)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set {
    public subscript(contains member: Element) -> Bool {
        get { contains(member) }
        set { self = newValue ? union([member]) : subtracting([member]) }
    }
}
