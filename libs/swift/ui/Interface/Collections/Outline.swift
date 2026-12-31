internal import Algorithms
internal import Foundation
internal import HashTreeCollections
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Outline<Item: Identifiable> where Item.ID: Sendable {
    public struct Row: Identifiable {
        public let item: Item
        public let parent: Item.ID?
        public let depth: Int
        fileprivate let position: Int
        fileprivate(set) var children: [Item.ID]?

        public var id: Item.ID { item.id }
        public var isBranch: Bool { children != nil }
    }

    private let entries: OrderedDictionary<Item.ID, Row>
    private let roots: [Item.ID]
    let isComplete: Bool
    public let isFlat: Bool

    public init(_ items: [Item], children: (Item) -> [Item]? = { _ in nil }) {
        var (entries, roots, complete) = (OrderedDictionary<Item.ID, Row>(), [Item.ID](), true)
        var pending = items.reversed().map { item in (item: item, parent: Item.ID?.none, depth: 0) }
        while let (item, parent, depth) = pending.popLast() {
            switch entries[item.id] {
            case .some: complete = false
            case nil:
                let nested = children(item)
                let position = parent.flatMap { entries[$0]?.children?.count } ?? roots.count
                entries[item.id] = Row(item: item, parent: parent, depth: depth, position: position, children: nested.map { _ in [] })
                switch parent {
                case let id?: entries[id]?.children?.append(item.id)
                case nil: roots.append(item.id)
                }
                pending.append(contentsOf: (nested ?? []).reversed().lazy.map { child in (child, item.id, depth + 1) })
            }
        }
        (self.entries, self.roots, isComplete) = (entries, roots, complete)
        isFlat = !entries.values.contains(where: \.isBranch)
    }

    // --- [QUERIES]

    public var rows: [Row] { entries.values.elements }
    var ids: OrderedSet<Item.ID> { entries.keys }

    public subscript(id: Item.ID) -> Row? { entries[id] }

    public func children(of parent: Item.ID?) -> [Item.ID] { parent.map { entries[$0]?.children ?? [] } ?? roots }
    public func ancestors(of id: Item.ID) -> some Sequence<Item.ID> { sequence(first: id) { entries[$0]?.parent }.dropFirst() }

    public func includingAncestors(of matches: Set<Item.ID>) -> Set<Item.ID> {
        Set(matches.reduce(TreeSet(matches)) { included, id in included.union(ancestors(of: id).prefix { !included.contains($0) }) })
    }

    public func visible(expanded: Set<Item.ID>) -> [Row] {
        isFlat
            ? rows
            : Array(
                sequence(state: Array(roots.reversed())) { pending in
                    pending.popLast().flatMap { entries[$0] }.map { row in
                        pending.append(contentsOf: expanded.contains(row.id) ? (row.children ?? []).reversed() : [])
                        return row
                    }
                })
    }

    func sections(of rows: [Row], titled title: (Item) -> LocalizedStringResource?) -> [(title: LocalizedStringResource?, rows: ArraySlice<Row>)] {
        func rootTitle(of row: Row) -> LocalizedStringResource? {
            let root = ancestors(of: row.id).reduce(row.id) { _, ancestor in ancestor }
            return entries[root].flatMap { title($0.item) }
        }
        return rows.chunked { previous, next in next.depth > 0 || title(next.item) == rootTitle(of: previous) }.map { rows in (rows.first.flatMap { title($0.item) }, rows) }
    }

    // --- [NAVIGATION]

    public func stepping(_ delta: RovingDelta, from current: Item.ID?, expanded: Set<Item.ID>, where isReachable: (Item) -> Bool = { _ in true }) -> (current: Item.ID?, expanded: Set<Item.ID>) {
        stepping(delta, from: current, expanded: expanded, among: reachable(in: visible(expanded: expanded), where: isReachable))
    }

    func reachable(in rows: [Row], where isReachable: (Item) -> Bool) -> OrderedSet<Item.ID> {
        OrderedSet(uncheckedUniqueElements: rows.compactMap { row in row.isBranch || isReachable(row.item) ? row.id : nil })
    }

    func stepping(_ delta: RovingDelta, from current: Item.ID?, expanded: Set<Item.ID>, among reachable: OrderedSet<Item.ID>) -> (current: Item.ID?, expanded: Set<Item.ID>) {
        let row = current.flatMap { reachable.contains($0) ? entries[$0] : nil }
        let branch = row.flatMap { $0.isBranch ? $0.id : nil }
        return switch (delta, branch) {
        case (.right, let id?) where !expanded.contains(id): (id, expanded.union([id]))
        case (.right, let id?): (children(of: id).first(where: reachable.contains) ?? id, expanded)
        case (.left, let id?) where expanded.contains(id): (id, expanded.subtracting([id]))
        case (.left, _): (row?.parent ?? row?.id, expanded)
        case (.right, nil): (row?.id, expanded)
        case (.home, _), (.end, _), (.up, _), (.down, _), (.pageUp, _), (.pageDown, _): (RovingFocus.step(in: reachable, current: current, delta: delta), expanded)
        }
    }

    // --- [REORDERING]

    public func steps(for id: Item.ID) -> [ReorderStep<Item.ID, Item.ID?>] {
        entries[id].map { row in
            let previous = sibling(-1, from: id)
            let above = previous.map { ReorderDifference<Item.ID, Item.ID?>.Destination(position: .before($0), collectionID: row.parent) }
            let inside = previous.flatMap { entries[$0]?.isBranch == true ? $0 : nil }.map { ReorderDifference<Item.ID, Item.ID?>.Destination(position: .end, collectionID: $0) }
            let steps: [(Edge, LocalizedStringResource, ReorderDifference<Item.ID, Item.ID?>.Destination?)] = [
                (.top, .moveUp, above), (.bottom, .moveDown, sibling(1, from: id).map(destination(after:))), (.leading, .outdent, row.parent.map(destination(after:))), (.trailing, .indent, inside)
            ]
            return steps.compactMap { edge, title, destination in destination.map { ReorderStep(edge: edge, title: title, destination: $0) } }
        } ?? []
    }

    private func sibling(_ offset: Int, from id: Item.ID) -> Item.ID? {
        entries[id].flatMap { row in
            let siblings = children(of: row.parent)
            let index = row.position + offset
            return siblings.indices.contains(index) ? siblings[index] : nil
        }
    }

    private func destination(after id: Item.ID) -> ReorderDifference<Item.ID, Item.ID?>.Destination {
        .init(position: sibling(1, from: id).map { .before($0) } ?? .end, collectionID: entries[id]?.parent)
    }
}

extension Outline: Sendable where Item: Sendable {}
extension Outline.Row: Sendable where Item: Sendable {}
