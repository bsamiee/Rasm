import OrderedCollections

// --- [MODELS] ----------------------------------------------------------------------------

public struct SidebarArrangement<ID: Hashable & Sendable>: Sendable {
    public var order: [ID]
    public var hidden: Set<ID>

    public init(order: [ID] = [], hidden: Set<ID> = []) {
        self.order = order
        self.hidden = hidden
    }

    public func arranged<Item: Identifiable>(_ items: [Item], keeping selection: ID? = nil) -> [Item] where Item.ID == ID {
        let itemsByID = OrderedDictionary(items.lazy.map { item in (item.id, item) }, uniquingKeysWith: { first, _ in first })
        let available = itemsByID.keys
        let ordered = OrderedSet(order).intersection(available).appending(contentsOf: available)
        let visible = ordered.compactMap { id -> Item? in
            id == selection || !hidden.contains(id) ? itemsByID[id] : nil
        }
        return visible.isEmpty ? ordered.compactMap { itemsByID[$0] } : visible
    }
}

extension SidebarArrangement: Codable where ID: Codable {}
