public import Foundation
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum BoardDirection: Hashable, CaseIterable, Sendable {
    case up
    case down
    case previous
    case next

    public var label: LocalizedStringResource {
        switch self {
            case .up: .moveUp
            case .down: .moveDown
            case .previous: .moveToPreviousColumn
            case .next: .moveToNextColumn
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct BoardColumn<ID: Hashable & Sendable, Card: Identifiable>: Identifiable where Card.ID: Sendable {
    public let id: ID
    public var title: Text
    public var cards: [Card]
    public var capacity: Int?

    public init(id: ID, title: Text, cards: [Card], capacity: Int? = nil) {
        self.id = id
        self.title = title
        self.cards = cards
        self.capacity = capacity.flatMap { value in value >= 0 ? value : nil }
    }
}

extension BoardColumn: Sendable where Card: Sendable {}

public struct BoardSnapshot<ID: Hashable & Sendable, Card: Identifiable> where Card.ID: Sendable {
    // --- [LOCATION]

    public struct Location: Hashable, Sendable {
        public let column: Int
        public let row: Int

        public init(column: Int, row: Int) {
            self.column = column
            self.row = row
        }
    }

    public struct Move: Equatable, Sendable {
        public let sources: [Location]
        public let destination: Location

        public var changesOrder: Bool {
            sources.enumerated().contains { offset, source in
                source.column != destination.column || source.row != destination.row + offset
            }
        }
    }

    // --- [STATE]

    public private(set) var columnsByID: OrderedDictionary<ID, BoardColumn<ID, Card>>
    public private(set) var cardLocations: [Card.ID: Location]

    public var columns: [BoardColumn<ID, Card>] {
        columnsByID.values.elements
    }

    public init?(_ columns: [BoardColumn<ID, Card>]) {
        var byID: OrderedDictionary<ID, BoardColumn<ID, Card>> = [:]
        var locations: [Card.ID: Location] = [:]
        for (columnOffset, column) in columns.enumerated() {
            guard byID[column.id] == nil else { return nil }
            byID[column.id] = column
            for (rowOffset, card) in column.cards.enumerated() {
                guard locations.updateValue(Location(column: columnOffset, row: rowOffset), forKey: card.id) == nil else {
                    return nil
                }
            }
        }
        columnsByID = byID
        cardLocations = locations
    }

    // --- [QUERIES]

    public func columnID(containing cardID: Card.ID) -> ID? {
        cardLocations[cardID].map { location in columnsByID.keys[location.column] }
    }

    public func isEmptyColumn(_ id: ID) -> Bool {
        columnsByID[id]?.cards.isEmpty == true
    }

    public func destination(
        _ direction: BoardDirection,
        for cardID: Card.ID,
    ) -> ReorderDifference<Card.ID, ID>.Destination? {
        guard let source = cardLocations[cardID] else { return nil }
        let sourceColumn = columnsByID.values[source.column]
        let target: (column: Int, row: Int)? =
            switch direction {
                case .up:
                    source.row > 0 ? (source.column, source.row - 1) : nil
                case .down:
                    source.row < sourceColumn.cards.count - 1 ? (source.column, source.row + 2) : nil
                case .previous:
                    (source.column - 1, source.row)
                case .next:
                    (source.column + 1, source.row)
            }
        guard let target, columnsByID.values.indices.contains(target.column) else { return nil }
        let destinationColumn = columnsByID.values[target.column]
        let position: ReorderDifference<Card.ID, ID>.Destination.Position =
            destinationColumn.cards.indices.contains(target.row)
            ? .before(destinationColumn.cards[target.row].id)
            : .end
        return ReorderDifference<Card.ID, ID>.Destination(position: position, collectionID: destinationColumn.id)
    }

    // --- [TRANSITIONS]

    public func plan(
        _ ids: [Card.ID],
        to destination: ReorderDifference<Card.ID, ID>.Destination,
        allows: (Card, ID, ID) -> Bool = { _, _, _ in true },
    ) -> Move? {
        guard !ids.isEmpty, let targetIndex = columnsByID.index(forKey: destination.collectionID) else { return nil }
        let moving = OrderedSet(ids)
        guard moving.count == ids.count else { return nil }

        let targetRow: Int? =
            switch destination.position {
                case .before(let anchorID):
                    !moving.contains(anchorID)
                        ? cardLocations[anchorID].flatMap { anchor in anchor.column == targetIndex ? anchor.row : nil }
                        : nil
                case .end:
                    columnsByID.values[targetIndex].cards.endIndex
            }
        guard let targetRow else { return nil }

        let sources = ids.compactMap { id in cardLocations[id] }
        guard sources.count == ids.count else { return nil }
        let permitted = sources.allSatisfy { source in
            guard source.column != targetIndex else { return true }
            let sourceColumn = columnsByID.values[source.column]
            return allows(sourceColumn.cards[source.row], sourceColumn.id, destination.collectionID)
        }
        guard permitted else { return nil }
        let removedBeforeTarget = sources.count { source in source.column == targetIndex && source.row < targetRow }
        return Move(sources: sources, destination: Location(column: targetIndex, row: targetRow - removedBeforeTarget))
    }

    public func applying(_ move: Move) -> Self {
        var updated = self
        let removals = Dictionary(grouping: move.sources, by: \.column)
        let incoming = move.sources.map { source in columnsByID.values[source.column].cards[source.row] }

        for (columnIndex, sources) in removals {
            let key = updated.columnsByID.keys[columnIndex]
            updated.columnsByID[key]?.cards.remove(atOffsets: IndexSet(sources.map(\.row)))
        }
        let targetKey = updated.columnsByID.keys[move.destination.column]
        updated.columnsByID[targetKey]?.cards.insert(contentsOf: incoming, at: move.destination.row)

        for columnIndex in Set(removals.keys).union([move.destination.column]) {
            let key = updated.columnsByID.keys[columnIndex]
            guard let cards = updated.columnsByID[key]?.cards else { continue }
            for (rowIndex, card) in cards.enumerated() {
                updated.cardLocations[card.id] = Location(column: columnIndex, row: rowIndex)
            }
        }
        return updated
    }
}

extension BoardSnapshot: Sendable where Card: Sendable {}
