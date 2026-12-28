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
        let identified = IdentifiedArray(columns, uniquingIDsWith: { first, _ in first })
        let entries = Self.locations(in: columns)
        locations = TreeDictionary(entries, uniquingKeysWith: { first, _ in first })
        self.columns = identified
        switch identified.count == columns.count && locations.count == entries.count {
        case true: break
        case false: return nil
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
        columns[id: destination.collectionID].flatMap { column in
            let fits = column.capacity.map { column.cards.count + cards.count <= $0 } ?? true
            return (fits ? column.cards.receiving(cards, at: destination.position) : nil).flatMap { received in
                var updated = columns
                updated[id: column.id]?.cards = received
                return Self(updated.elements)
            }
        }
    }

    public func removing(_ ids: Set<Card.ID>) -> Self {
        var updated = self
        updated.columns = IdentifiedArray(
            uniqueElements: columns.map { column in
                var kept = column
                kept.cards.removeAll { ids.contains($0.id) }
                return kept
            })
        updated.locations = TreeDictionary(uniqueKeysWithValues: Self.locations(in: updated.columns))
        return updated
    }

    // --- [MOVES]

    public func steps(for card: Card.ID, allows: (Card, ID, ID) -> Bool = { _, _, _ in true }) -> [ReorderStep<Card.ID, ID>] {
        locations[card].map { place in
            let cards = columns[place.column].cards
            let beside = { (column: Int) -> ReorderDifference<Card.ID, ID>.Destination? in
                columns.indices.contains(column) ? .init(position: columns[column].cards.dropFirst(place.row).first.map { .before($0.id) } ?? .end, collectionID: columns[column].id) : nil
            }
            let above = cards[..<place.row].last.map { ReorderDifference<Card.ID, ID>.Destination(position: .before($0.id), collectionID: columns[place.column].id) }
            let below = cards.dropFirst(place.row + 1).first.map { _ in
                ReorderDifference<Card.ID, ID>.Destination(position: cards.dropFirst(place.row + 2).first.map { .before($0.id) } ?? .end, collectionID: columns[place.column].id)
            }
            let steps: [(Edge, LocalizedStringResource, ReorderDifference<Card.ID, ID>.Destination?)] = [
                (.top, .moveUp, above), (.bottom, .moveDown, below), (.leading, .moveToPreviousColumn, beside(place.column - 1)), (.trailing, .moveToNextColumn, beside(place.column + 1))
            ]
            return steps.compactMap { edge, title, destination in destination.flatMap { canMove([card], to: $0, allows: allows) ? ReorderStep(edge: edge, title: title, destination: $0) : nil } }
        } ?? []
    }

    public func canMove(_ ids: [Card.ID], to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool = { _, _, _ in true }) -> Bool {
        arrangement(moving: ids, to: destination, allows: allows) != nil
    }

    public func moving(_ ids: [Card.ID], to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool = { _, _, _ in true }) -> Self? {
        arrangement(moving: ids, to: destination, allows: allows).map { arranged in
            let moving = Set(ids)
            var updated = self
            arranged.sources.forEach { column in updated.columns[column].cards.removeAll { moving.contains($0.id) } }
            updated.columns[arranged.target].cards = arranged.cards
            arranged.sources.union([arranged.target]).forEach { column in
                updated.locations.merge(updated.columns[column].cards.enumerated().map { row, card in (card.id, Location(column: column, row: row)) }) { _, current in current }
            }
            return updated
        }
    }

    private func arrangement(moving ids: [Card.ID], to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool) -> (target: Int, cards: [Card], sources: Set<Int>)? {
        let requested = Set(ids)
        let (places, moved) = ordered(requested)
        return columns.index(id: destination.collectionID).flatMap { target in
            let column = columns[target]
            let arriving = places.count { $0.column != target }
            let isKnown = !requested.isEmpty && places.count == requested.count
            let fits = arriving == 0 || column.capacity.map { column.cards.count + arriving <= $0 } ?? true
            let isAllowed = zip(places, moved).allSatisfy { place, card in allows(card, columns[place.column].id, column.id) }
            return (isKnown && fits && isAllowed ? column.cards.receiving(moved, at: destination.position) : nil).map { (target, $0, Set(places.map(\.column))) }
        }
    }
}

extension Board: Sendable where Card: Sendable {}
