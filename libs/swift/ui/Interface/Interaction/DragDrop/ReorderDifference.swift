internal import Algorithms
public import Foundation
public import OrderedCollections
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ReorderDifference where ItemID: Hashable, CollectionID == ReorderableSingleCollectionIdentifier {
    public func move(in ids: some Collection<ItemID>) -> (from: IndexSet, to: Int)? { Self.move(sources: sources, position: destination.position, in: ids) }

    public func apply<C: RangeReplaceableCollection>(to items: inout C) where C.Element: Identifiable, C.Element.ID == ItemID {
        Self.apply(sources: sources, position: destination.position, to: &items)
    }
}

extension ReorderDifference where ItemID: Hashable, CollectionID: Hashable {
    public static func move(sources: [ItemID], position: Destination.Position, in ids: some Collection<ItemID>) -> (from: IndexSet, to: Int)? {
        let available = OrderedSet(ids)
        let offsets = IndexSet(sources.compactMap(available.firstIndex(of:)))
        let destination = insertionIndex(at: position, in: available)
        switch destination {
        case let index? where !offsets.isEmpty && offsets.count == sources.count && available.count == ids.count && !offsets.contains(index):
            let unchanged = offsets.rangeView.first.map { range in range.count == offsets.count && range.upperBound == index } ?? false
            return unchanged ? nil : (offsets, index)
        default: return nil
        }
    }

    public static func apply<C: RangeReplaceableCollection>(sources: [ItemID], position: Destination.Position, to items: inout C) where C.Element: Identifiable, C.Element.ID == ItemID {
        let ids = items.lazy.map(\.id)
        let moving = Set(sources)
        switch move(sources: sources, position: position, in: ids) {
        case nil: break
        case let plan?:
            let (remaining, extracted) = items.partitioned { item in moving.contains(item.id) }
            let insertion = plan.to - plan.from.count(in: 0..<plan.to)
            items = C(chain(chain(remaining.prefix(insertion), extracted), remaining.dropFirst(insertion)))
        }
    }

    public static func apply<C: RangeReplaceableCollection>(sources: [ItemID], position: Destination.Position, to collections: inout OrderedDictionary<CollectionID, C>, targetCollection: CollectionID)
    where C.Element: Identifiable, C.Element.ID == ItemID {
        let moving = Set(sources)
        let ids = collections.values.flatMap { collection in collection.map(\.id) }
        let available = Set(ids)
        let targetIDs = collections[targetCollection].map { collection in collection.map(\.id).filter { !moving.contains($0) } }
        let destination = targetIDs.flatMap { insertionIndex(at: position, in: OrderedSet($0)) }
        switch (moving.isEmpty, moving.count == sources.count, available.count == ids.count, moving.isSubset(of: available), destination) {
        case (false, true, true, true, let destination?):
            let parts = collections.mapValues { collection in collection.partitioned { item in moving.contains(item.id) } }
            let incoming = parts.values.lazy.flatMap(\.1)
            let remaining = parts[targetCollection]?.0 ?? []
            let target = C(chain(chain(remaining.prefix(destination), incoming), remaining.dropFirst(destination)))
            collections = parts.mapValues { part in C(part.0) }
            collections[targetCollection] = target
        default: break
        }
    }

    public func apply<C: RangeReplaceableCollection>(to collections: inout OrderedDictionary<CollectionID, C>, targetCollection: CollectionID) where C.Element: Identifiable, C.Element.ID == ItemID {
        Self.apply(sources: sources, position: destination.position, to: &collections, targetCollection: targetCollection)
    }

    private static func insertionIndex(at position: Destination.Position, in ids: OrderedSet<ItemID>) -> Int? {
        switch position {
        case .before(let anchor): ids.firstIndex(of: anchor)
        case .end: ids.endIndex
        }
    }
}
