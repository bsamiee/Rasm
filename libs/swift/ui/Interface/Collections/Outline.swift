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
        public let isBranch: Bool

        public var id: Item.ID { item.id }
    }

    private let entries: OrderedDictionary<Item.ID, Row>
    let isComplete: Bool
    private let branches: [Item.ID?: [Item.ID]]

    public init(_ items: [Item], children: @escaping (Item) -> [Item]? = { _ in nil }) {
        let visits = Array(
            sequence(state: (pending: items.reversed().map { item in (item: item, parent: Item.ID?.none, depth: 0) }, seen: Set<Item.ID>())) { state -> Row?? in
                state.pending.popLast().map { entry in
                    switch state.seen.insert(entry.item.id).inserted {
                    case true:
                        let nested = children(entry.item)
                        state.pending.append(contentsOf: (nested ?? []).reversed().map { ($0, entry.item.id, entry.depth + 1) })
                        return Row(item: entry.item, parent: entry.parent, depth: entry.depth, isBranch: nested != nil)
                    case false: return nil
                    }
                }
            })
        entries = OrderedDictionary(uniqueKeysWithValues: visits.compactMap { visit in visit.map { row in (row.id, row) } })
        isComplete = entries.count == visits.count
        branches = Dictionary(grouping: entries.values, by: \.parent).mapValues { rows in rows.map(\.id) }
    }

    // --- [ROWS]

    public var rows: [Row] { entries.values.elements }

    var ids: OrderedSet<Item.ID> { entries.keys }

    public var isFlat: Bool { children(of: nil).count == entries.count }

    public subscript(id: Item.ID) -> Row? { entries[id] }

    public func children(of parent: Item.ID?) -> [Item.ID] { branches[parent] ?? [] }

    public func ancestors(of id: Item.ID) -> some Sequence<Item.ID> { sequence(first: id) { entries[$0]?.parent }.dropFirst() }

    public func includingAncestors(of matches: Set<Item.ID>) -> Set<Item.ID> {
        Set(matches.reduce(TreeSet(matches)) { included, id in included.union(ancestors(of: id).prefix { !included.contains($0) }) })
    }

    public func visible(expanded: Set<Item.ID>) -> [Row] {
        isFlat
            ? rows
            : Array(
                sequence(state: children(of: nil).reversed()) { pending in
                    pending.popLast().flatMap { entries[$0] }.map { row in
                        pending.append(contentsOf: expanded.contains(row.id) ? children(of: row.id).reversed() : [])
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
        let row = current.flatMap(reachable.firstIndex(of:)).flatMap { entries[reachable[$0]] }
        let branch = row.flatMap { $0.isBranch ? $0.id : nil }
        return switch (delta, branch) {
        case (.right, let id?) where !expanded.contains(id): (id, expanded.union([id]))
        case (.right, let id?): (children(of: id).first(where: reachable.contains) ?? id, expanded)
        case (.left, let id?) where expanded.contains(id): (id, expanded.subtracting([id]))
        case (.left, _): (row?.parent ?? row?.id, expanded)
        case (.right, nil): (row?.id, expanded)
        case (.home, _): (reachable.first, expanded)
        case (.end, _): (reachable.last, expanded)
        case (.up, _): (RovingFocus.step(in: reachable, current: current, offset: -1), expanded)
        case (.down, _): (RovingFocus.step(in: reachable, current: current, offset: 1), expanded)
        case (.pageUp(let count), _): (RovingFocus.step(in: reachable, current: current, offset: -max(0, count)), expanded)
        case (.pageDown(let count), _): (RovingFocus.step(in: reachable, current: current, offset: max(0, count)), expanded)
        }
    }

    // --- [REORDERING]

    public func steps(for id: Item.ID) -> [ReorderStep<Item.ID, Item.ID?>] {
        entries[id].map { row in
            let siblings = children(of: row.parent)
            let index = siblings.firstIndex(of: id) ?? 0
            let previous = siblings[..<index].last
            let next = siblings.dropFirst(index + 1).first
            let above = previous.map { ReorderDifference<Item.ID, Item.ID?>.Destination(position: .before($0), collectionID: row.parent) }
            let inside = previous.flatMap { entries[$0]?.isBranch == true ? $0 : nil }.map { ReorderDifference<Item.ID, Item.ID?>.Destination(position: .end, collectionID: $0) }
            let steps: [(Edge, LocalizedStringResource, ReorderDifference<Item.ID, Item.ID?>.Destination?)] = [
                (.top, .moveUp, above), (.bottom, .moveDown, next.map { destination(after: $0, in: row.parent) }),
                (.leading, .outdent, row.parent.map { destination(after: $0, in: entries[$0]?.parent) }), (.trailing, .indent, inside)
            ]
            return steps.compactMap { edge, title, destination in destination.map { ReorderStep(edge: edge, title: title, destination: $0) } }
        } ?? []
    }

    private func destination(after id: Item.ID, in parent: Item.ID?) -> ReorderDifference<Item.ID, Item.ID?>.Destination {
        .init(position: children(of: parent).drop { $0 != id }.dropFirst().first.map { .before($0) } ?? .end, collectionID: parent)
    }
}

extension Outline: Sendable where Item: Sendable {}
extension Outline.Row: Sendable where Item: Sendable {}
