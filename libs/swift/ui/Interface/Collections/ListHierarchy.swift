internal import HashTreeCollections
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum ListPlacementDirection: CaseIterable, Hashable {
    case up
    case down
    case outdent
    case indent
}

// --- [MODELS] --------------------------------------------------------------------------

struct ListHierarchy<Item: Identifiable & Sendable> where Item.ID: Sendable {
    // --- [TYPES]

    struct Row: Identifiable, Sendable {
        let item: Item
        let parent: Item.ID?
        let root: Item.ID
        let depth: Int
        let isBranch: Bool
        var id: Item.ID { item.id }
    }

    // --- [STORAGE]

    let rows: OrderedDictionary<Item.ID, Row>
    private let siblings: [Item.ID?: OrderedSet<Item.ID>]
    let isUnique: Bool

    init(_ items: [Item], children: ((Item) -> [Item]?)?) {
        let roots = items.reversed().map { item in (item: item, parent: Item.ID?.none, root: item.id, depth: 0) }
        let entries = sequence(state: (pending: roots, seen: Set<Item.ID>())) { state -> Row?? in
            state.pending.popLast().map { entry -> Row? in
                let new = state.seen.insert(entry.item.id).inserted ? entry : nil
                return new.map { next in
                    let descendants = children?(next.item)
                    state.pending.append(contentsOf: (descendants ?? []).reversed().map { ($0, .some(next.item.id), next.root, next.depth + 1) })
                    return Row(item: next.item, parent: next.parent, root: next.root, depth: next.depth, isBranch: descendants != nil)
                }
            }
        }.reduce(into: (rows: OrderedDictionary<Item.ID, Row>(), isUnique: true)) { result, row in
            switch row {
            case let row?: result.rows[row.id] = row
            case nil: result.isUnique = false
            }
        }
        rows = entries.rows
        isUnique = entries.isUnique
        siblings = Dictionary(grouping: rows.values, by: \.parent).mapValues { branch in OrderedSet(branch.map(\.id)) }
    }

    // --- [VISIBILITY]

    func children(of parent: Item.ID?) -> OrderedSet<Item.ID> { siblings[parent] ?? [] }

    func ancestors(of id: Item.ID) -> some Sequence<Item.ID> {
        sequence(state: rows[id]?.parent) { next in
            next.map { parent in
                next = rows[parent]?.parent
                return parent
            }
        }
    }

    func includingAncestors(of matches: Set<Item.ID>) -> Set<Item.ID> { Set(matches.reduce(TreeSet(matches)) { included, id in included.union(ancestors(of: id).prefix { !included.contains($0) }) }) }

    func visible(expanded: Set<Item.ID>, including included: Set<Item.ID>? = nil) -> [Row] {
        let isIncluded: (Item.ID) -> Bool = { included?.contains($0) ?? true }
        let roots = children(of: nil).reversed().filter(isIncluded)
        return Array(
            sequence(state: roots) { pending in
                pending.popLast().flatMap { rows[$0] }.map { row in
                    let descendants = expanded.contains(row.id) ? children(of: row.id) : []
                    pending.append(contentsOf: descendants.reversed().lazy.filter(isIncluded))
                    return row
                }
            })
    }

    // --- [PLACEMENT]

    func destination(after row: Row, excluding moving: Set<Item.ID> = []) -> ReorderDifference<Item.ID, Item.ID?>.Destination {
        let siblings = children(of: row.parent)
        let anchor = siblings.firstIndex(of: row.id).flatMap { index in siblings.dropFirst(index + 1).first { !moving.contains($0) } }
        return .init(position: anchor.map { .before($0) } ?? .end, collectionID: row.parent)
    }

    func destination(_ direction: ListPlacementDirection, for id: Item.ID) -> ReorderDifference<Item.ID, Item.ID?>.Destination? {
        rows[id].flatMap { row in
            let siblings = children(of: row.parent)
            let index = siblings.firstIndex(of: id) ?? siblings.startIndex
            let destination: ReorderDifference<Item.ID, Item.ID?>.Destination? =
                switch direction {
                case .up where index > siblings.startIndex: .init(position: .before(siblings[index - 1]), collectionID: row.parent)
                case .down where index < siblings.endIndex - 1: .init(position: siblings.indices.contains(index + 2) ? .before(siblings[index + 2]) : .end, collectionID: row.parent)
                case .indent where index > siblings.startIndex && rows[siblings[index - 1]]?.isBranch == true: .init(position: .end, collectionID: siblings[index - 1])
                case .outdent: row.parent.flatMap { rows[$0] }.map { destination(after: $0) }
                default: nil
                }
            return destination
        }
    }

    func moving(_ ids: [Item.ID], to destination: ReorderDifference<Item.ID, Item.ID?>.Destination, allows: (Item, Item.ID?, Item.ID?) -> Bool) -> [Item.ID]? {
        let selected = Set(ids)
        let parent = destination.collectionID
        let destinationExists = parent.map { rows[$0]?.isBranch == true && !selected.contains($0) && !ancestors(of: $0).contains(where: selected.contains) } ?? true
        let siblings = children(of: parent)
        let insertion: Int? =
            switch destination.position {
            case .before(let anchor) where !selected.contains(anchor): siblings.firstIndex(of: anchor)
            case .before: nil
            case .end: siblings.endIndex
            }
        switch (isUnique && !selected.isEmpty && selected.count == ids.count && selected.allSatisfy({ rows[$0] != nil }), destinationExists, insertion) {
        case (true, true, let insertion?):
            let roots = ids.lazy.filter { id in !ancestors(of: id).contains(where: selected.contains) }.compactMap(rows.index(forKey:)).sorted().map { rows.elements[$0].key }
            let start = insertion - roots.count
            let unchanged = start >= siblings.startIndex && siblings[start..<insertion].elementsEqual(roots)
            let permitted = roots.allSatisfy { id in rows[id].map { row in allows(row.item, row.parent, parent) } == true }
            return !unchanged && permitted ? roots : nil
        default: return nil
        }
    }

    func applying(_ sources: [Item.ID], to destination: ReorderDifference<Item.ID, Item.ID?>.Destination, children path: WritableKeyPath<Item, [Item]?>?) -> [Item] {
        let moving = Set(sources)
        let incoming = sources.compactMap { rows[$0]?.item }
        let target = destination.collectionID
        let affected = Set(sources.flatMap(ancestors(of:))).union(target.map { [$0] + Array(ancestors(of: $0)) } ?? [])
        func content(_ parent: Item.ID?, _ edits: TreeDictionary<Item.ID, Item>) -> [Item] {
            let remaining = children(of: parent).filter { !moving.contains($0) }
            let existing = remaining.compactMap { id in edits[id] ?? rows[id]?.item }
            switch (parent == target, destination.position) {
            case (false, _): return existing
            case (true, .end): return existing + incoming
            case (true, .before(let anchor)):
                let split = remaining.firstIndex(of: anchor) ?? remaining.endIndex
                return Array(existing[..<split]) + incoming + Array(existing[split...])
            }
        }
        let edits: TreeDictionary<Item.ID, Item> =
            switch path {
            case let children?:
                affected.compactMap { rows[$0] }.sorted { left, right in left.depth > right.depth }.reduce(TreeDictionary<Item.ID, Item>()) { edits, row in
                    var item = row.item
                    item[keyPath: children] = content(row.id, edits)
                    return edits.merging(CollectionOfOne((row.id, item))) { _, updated in updated }
                }
            case nil: [:]
            }
        return content(nil, edits)
    }
}
