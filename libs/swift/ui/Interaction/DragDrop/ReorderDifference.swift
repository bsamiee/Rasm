public import Foundation
public import OrderedCollections
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ReorderDifference where ItemID: Hashable, CollectionID == ReorderableSingleCollectionIdentifier {
    public func move(in ids: [ItemID]) -> (from: IndexSet, to: Int)? {
        Self.move(sources: sources, position: destination.position, in: ids)
    }

    public func apply<C: RangeReplaceableCollection>(to items: inout C)
    where C.Element: Identifiable, C.Element.ID == ItemID {
        Self.apply(sources: sources, position: destination.position, to: &items)
    }
}

extension ReorderDifference where ItemID: Hashable, CollectionID: Hashable {
    public static func move(
        sources: [ItemID],
        position: Destination.Position,
        in ids: [ItemID],
    ) -> (from: IndexSet, to: Int)? {
        let moving = Set(sources)
        guard !moving.isEmpty, moving.count == sources.count else { return nil }
        let available = Set(ids)
        guard available.count == ids.count, moving.isSubset(of: available) else { return nil }

        let destinationOffset: Int? =
            switch position {
                case .before(let anchor):
                    ids.firstIndex(of: anchor).flatMap { index in moving.contains(anchor) ? nil : index }
                case .end:
                    ids.endIndex
            }
        guard let destinationOffset else { return nil }

        let offsets = IndexSet(ids.indices.lazy.filter { index in moving.contains(ids[index]) })
        if let range = offsets.rangeView.first,
            range.count == offsets.count,
            range.upperBound == destinationOffset
        {
            return nil
        }
        return (offsets, destinationOffset)
    }

    public static func apply<C: RangeReplaceableCollection>(
        sources: [ItemID],
        position: Destination.Position,
        to items: inout C,
    ) where C.Element: Identifiable, C.Element.ID == ItemID {
        let moving = Set(sources)
        guard !moving.isEmpty else { return }
        let extracted = items.filter { item in moving.contains(item.id) }
        guard !extracted.isEmpty else { return }
        items.removeAll { item in moving.contains(item.id) }
        insert(extracted, at: position, into: &items)
    }

    public static func apply<C: RangeReplaceableCollection>(
        sources: [ItemID],
        position: Destination.Position,
        to collections: inout OrderedDictionary<CollectionID, C>,
        targetCollection: CollectionID,
    ) where C.Element: Identifiable, C.Element.ID == ItemID {
        let moving = Set(sources)
        guard !moving.isEmpty else { return }
        let extracted = collections.values.flatMap { collection in
            collection.filter { item in moving.contains(item.id) }
        }
        guard !extracted.isEmpty else { return }
        for index in collections.values.indices {
            collections.values[index].removeAll { item in moving.contains(item.id) }
        }
        var target = collections[targetCollection] ?? C()
        insert(extracted, at: position, into: &target)
        collections[targetCollection] = target
    }

    public func apply<C: RangeReplaceableCollection>(
        to collections: inout OrderedDictionary<CollectionID, C>,
        targetCollection: CollectionID,
    ) where C.Element: Identifiable, C.Element.ID == ItemID {
        Self.apply(
            sources: sources,
            position: destination.position,
            to: &collections,
            targetCollection: targetCollection,
        )
    }

    private static func insert<S: Collection, C: RangeReplaceableCollection>(
        _ extracted: S,
        at position: Destination.Position,
        into items: inout C,
    ) where S.Element == C.Element, C.Element: Identifiable, C.Element.ID == ItemID {
        switch position {
            case .before(let id):
                let index = items.firstIndex { item in item.id == id } ?? items.endIndex
                items.insert(contentsOf: extracted, at: index)
            case .end:
                items.append(contentsOf: extracted)
        }
    }
}
