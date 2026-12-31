internal import Algorithms
public import Foundation
internal import HashTreeCollections
public import IdentifiedCollections
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BoardColumn<ID: Hashable & Sendable, Card: Identifiable>: Identifiable where Card.ID: Sendable {
    public let id: ID
    public var title: LocalizedStringResource
    public var cards: [Card]
    @Init(default: nil) public var capacity: Int?
    @Init(default: nil) public var tint: SwiftUI.Color?
}

extension BoardColumn: Sendable where Card: Sendable {}

public struct Board<ID: Hashable & Sendable, Card: Identifiable> where Card.ID: Sendable {
    @MemberwiseInit(.public) public struct Location: Hashable, Sendable {
        public let column: Int
        public let row: Int
    }

    public private(set) var columns: IdentifiedArrayOf<BoardColumn<ID, Card>>
    private var locations: TreeDictionary<Card.ID, Location>

    public init?(_ columns: [BoardColumn<ID, Card>]) {
        let entries = Self.locations(in: columns)
        self.columns = IdentifiedArray(columns, uniquingIDsWith: { first, _ in first })
        locations = TreeDictionary(entries, uniquingKeysWith: { first, _ in first })
        switch (self.columns.count, locations.count) {
        case (columns.count, entries.count): return
        default: return nil
        }
    }

    private static func locations(in columns: some Collection<BoardColumn<ID, Card>>) -> [(Card.ID, Location)] {
        columns.enumerated().flatMap { column, entry in entry.cards.enumerated().map { row, card in (card.id, Location(column: column, row: row)) } }
    }

    // --- [LOCATIONS]

    public subscript(card: Card.ID) -> Card? { locations[card].map { columns[$0.column].cards[$0.row] } }

    public func location(of card: Card.ID) -> Location? { locations[card] }

    public func cards(_ ids: Set<Card.ID>) -> [Card] { ordered(ids).cards }

    private func ordered(_ ids: Set<Card.ID>) -> (places: [Location], cards: [Card]) {
        let places = ids.compactMap { locations[$0] }.sorted { first, second in (first.column, first.row) < (second.column, second.row) }
        return (places, places.map { columns[$0.column].cards[$0.row] })
    }

    func column(at leading: CGFloat, width: CGFloat, spacing: CGFloat) -> BoardColumn<ID, Card>? {
        let index = Int(exactly: ((leading + spacing / 2) / max(1, width + spacing)).rounded(.down))
        return index.flatMap { index in columns.indices.contains(index) ? columns[index] : nil }
    }

    public func card(nearest place: Location) -> Card.ID? {
        let target = max(columns.startIndex, place.column)
        return columns.indices.lazy.filter { !columns[$0].cards.isEmpty }.min { first, second in abs(first - target) < abs(second - target) }.map { column in
            let cards = columns[column].cards
            return cards[min(max(0, place.row), cards.count - 1)].id
        }
    }

    public func column(of card: Card.ID) -> BoardColumn<ID, Card>? { locations[card].map { columns[$0.column] } }

    func stepping(_ delta: RovingDelta, from card: Card.ID) -> Card.ID? {
        locations[card].flatMap { place in
            let cards = columns[place.column].cards
            func adjacent(_ column: BoardColumn<ID, Card>?) -> Card.ID { column.map { $0.cards[min(place.row, $0.cards.count - 1)].id } ?? card }
            return switch delta {
            case .up: cards[..<place.row].last?.id ?? card
            case .down: cards.dropFirst(place.row + 1).first?.id ?? card
            case .home: cards.first?.id
            case .end: cards.last?.id
            case .left: adjacent(columns[..<place.column].last { !$0.cards.isEmpty })
            case .right: adjacent(columns.dropFirst(place.column + 1).first { !$0.cards.isEmpty })
            case .pageUp, .pageDown: nil
            }
        }
    }

    // --- [CONTENT]

    public func inserting(_ cards: [Card], at destination: ReorderDifference<Card.ID, ID>.Destination) -> Self? {
        let arrivals = Set(cards.lazy.map(\.id))
        let isNew = !cards.isEmpty && arrivals.count == cards.count && arrivals.allSatisfy { locations[$0] == nil }
        let target = isNew ? columns.index(id: destination.collectionID).flatMap { target in admits(cards.count, to: target) ? target : nil } : nil
        return target.flatMap { target in columns[target].cards.receiving(cards, at: destination.position).map { received in replacing([target: received]) } }
    }

    public func removing(_ ids: Set<Card.ID>) -> Self {
        let places = Dictionary(grouping: ids.compactMap { locations[$0] }, by: \.column)
        var updated = replacing(places.mapKeyedValues { column, _ in columns[column].cards.filter { !ids.contains($0.id) } })
        ids.forEach { updated.locations[$0] = nil }
        return updated
    }

    private func admits(_ arriving: Int, to column: Int) -> Bool { arriving == 0 || columns[column].capacity.map { columns[column].cards.count + arriving <= $0 } ?? true }

    private func replacing(_ rows: [Int: [Card]]) -> Self {
        var updated = self
        rows.forEach { column, cards in updated.columns[column].cards = cards }
        updated.locations.merge(rows.lazy.flatMap { column, cards in cards.enumerated().map { row, card in (card.id, Location(column: column, row: row)) } }) { _, current in current }
        return updated
    }

    // --- [MOVES]

    public func steps(for card: Card.ID, allows: (Card, ID, ID) -> Bool = { _, _, _ in true }) -> [ReorderStep<Card.ID, ID>] { steps(for: [card], from: card, allows: allows) }

    func steps(for group: Set<Card.ID>, from card: Card.ID, allows: (Card, ID, ID) -> Bool) -> [ReorderStep<Card.ID, ID>] {
        func place(before anchor: Card?, in column: Int) -> ReorderDifference<Card.ID, ID>.Destination { .init(position: anchor.map { .before($0.id) } ?? .end, collectionID: columns[column].id) }
        func beside(_ column: Int, at row: Int) -> ReorderDifference<Card.ID, ID>.Destination? {
            columns.indices.contains(column) ? place(before: columns[column].cards.dropFirst(row).first { !group.contains($0.id) }, in: column) : nil
        }
        return locations[card].map { origin in
            let cards = columns[origin.column].cards
            let rows = group.compactMap { locations[$0] }.filter { $0.column == origin.column }.map(\.row).minAndMax() ?? (origin.row, origin.row)
            let below = cards.dropFirst(rows.max + 1)
            let steps: [(Edge, LocalizedStringResource, ReorderDifference<Card.ID, ID>.Destination?)] = [
                (.top, .moveUp, cards[..<rows.min].last.map { place(before: $0, in: origin.column) }),
                (.bottom, .moveDown, below.first.map { _ in place(before: below.dropFirst().first, in: origin.column) }), (.leading, .moveToPreviousColumn, beside(origin.column - 1, at: origin.row)),
                (.trailing, .moveToNextColumn, beside(origin.column + 1, at: origin.row))
            ]
            return steps.compactMap { edge, title, destination in destination.flatMap { canMove(group, to: $0, allows: allows) ? ReorderStep(edge: edge, title: title, destination: $0) : nil } }
        } ?? []
    }

    public func canMove(_ ids: some Sequence<Card.ID>, to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool = { _, _, _ in true }) -> Bool {
        admission(of: Set(ids), to: destination, allows: allows) != nil
    }

    public func moving(_ ids: some Sequence<Card.ID>, to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool = { _, _, _ in true }) -> Self? {
        let requested = Set(ids)
        return admission(of: requested, to: destination, allows: allows).flatMap { target, places, moved in
            columns[target].cards.receiving(moved, at: destination.position).map { received in
                let sources = Dictionary(uniqueKeysWithValues: Set(places.lazy.map(\.column)).map { column in (column, columns[column].cards.filter { !requested.contains($0.id) }) })
                return replacing(sources.merging([target: received]) { _, received in received })
            }
        }
    }

    private func admission(of requested: Set<Card.ID>, to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool) -> (target: Int, places: [Location], cards: [Card])?
    {
        let (places, moved) = ordered(requested)
        let isKnown = !requested.isEmpty && places.count == requested.count
        return (isKnown ? columns.index(id: destination.collectionID) : nil).flatMap { target in
            let isAnchored =
                switch destination.position {
                case .before(let anchor): !requested.contains(anchor) && locations[anchor]?.column == target
                case .end: true
                }
            let isAllowed = zip(places, moved).allSatisfy { place, card in allows(card, columns[place.column].id, columns[target].id) }
            return isAnchored && isAllowed && admits(places.count { $0.column != target }, to: target) ? (target, places, moved) : nil
        }
    }
}

extension Board: Sendable where Card: Sendable {}
