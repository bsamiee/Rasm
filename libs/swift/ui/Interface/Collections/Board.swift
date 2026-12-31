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
        let entries = columns.enumerated().flatMap { column, entry in Self.locations(of: entry.cards, in: column) }
        self.columns = IdentifiedArray(columns, uniquingIDsWith: { first, _ in first })
        locations = TreeDictionary(entries, uniquingKeysWith: { first, _ in first })
        switch (self.columns.count, locations.count) {
        case (columns.count, entries.count): return
        default: return nil
        }
    }

    private static func locations(of cards: [Card], in column: Int) -> some Sequence<(Card.ID, Location)> { cards.lazy.enumerated().map { row, card in (card.id, Location(column: column, row: row)) } }

    // --- [LOCATIONS]

    public subscript(card: Card.ID) -> Card? { locations[card].map { columns[$0.column].cards[$0.row] } }

    public func location(of card: Card.ID) -> Location? { locations[card] }
    public func column(of card: Card.ID) -> BoardColumn<ID, Card>? { locations[card].map { columns[$0.column] } }
    public func cards(_ ids: Set<Card.ID>) -> [Card] {
        ids.compactMap { locations[$0] }.sorted { first, second in (first.column, first.row) < (second.column, second.row) }.map { columns[$0.column].cards[$0.row] }
    }

    public func card(nearest place: Location) -> Card.ID? {
        let target = max(columns.startIndex, place.column)
        return columns.indices.lazy.filter { !columns[$0].cards.isEmpty }.min { first, second in abs(first - target) < abs(second - target) }.map { column in
            let cards = columns[column].cards
            return cards[min(max(0, place.row), cards.count - 1)].id
        }
    }

    func column(at leading: CGFloat, width: CGFloat, spacing: CGFloat) -> BoardColumn<ID, Card>? {
        let index = Int(exactly: ((leading + spacing / 2) / max(1, width + spacing)).rounded(.down))
        return index.flatMap { index in columns.indices.contains(index) ? columns[index] : nil }
    }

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
        updated.locations.merge(rows.lazy.flatMap { column, cards in Self.locations(of: cards, in: column) }) { _, current in current }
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
        return admission(of: requested, to: destination, allows: allows).flatMap { target in
            columns[target].cards.receiving(cards(requested), at: destination.position).map { received in
                let sources = Set(requested.compactMap { locations[$0]?.column }).subtracting([target])
                let updated = sources.map { column in (column, columns[column].cards.filter { !requested.contains($0.id) }) }
                return replacing(Dictionary(uniqueKeysWithValues: updated + [(target, received)]))
            }
        }
    }

    private func admission(of requested: Set<Card.ID>, to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool) -> Int? {
        (requested.isEmpty ? nil : columns.index(id: destination.collectionID)).flatMap { target in
            let isAnchored =
                switch destination.position {
                case .before(let anchor): !requested.contains(anchor) && locations[anchor]?.column == target
                case .end: true
                }
            let admitted =
                isAnchored && admits(requested.count { locations[$0]?.column != target }, to: target)
                && requested.allSatisfy { id in
                    locations[id].map { place in
                        let column = columns[place.column]
                        return allows(column.cards[place.row], column.id, destination.collectionID)
                    } == true
                }
            return admitted ? target : nil
        }
    }
}

extension Board: Sendable where Card: Sendable {}
