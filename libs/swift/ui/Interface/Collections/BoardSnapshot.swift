internal import Foundation
internal import HashTreeCollections
public import IdentifiedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum BoardDirection: Hashable, CaseIterable, Sendable {
    case up
    case down
    case previous
    case next

    init?(_ movement: RovingDelta) {
        switch movement {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .previous
        case .right: self = .next
        case .home, .end, .pageUp, .pageDown: return nil
        }
    }

    var label: LocalizedStringResource {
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
    public var tint: SwiftUI.Color?

    public init(id: ID, title: Text, cards: [Card], capacity: Int? = nil, tint: SwiftUI.Color? = nil) {
        self.id = id
        self.title = title
        self.cards = cards
        self.capacity = capacity.flatMap { value in value >= 0 ? value : nil }
        self.tint = tint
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
        fileprivate let cards: [Card.ID]
        fileprivate let target: ReorderDifference<Card.ID, ID>.Destination
        let sourceColumns: [ID]
        let sources: [Location]
        let destination: Location

        public var changesOrder: Bool { sources.enumerated().contains { offset, source in source.column != destination.column || source.row != destination.row + offset } }
    }

    // --- [STATE]

    public private(set) var columns: IdentifiedArrayOf<BoardColumn<ID, Card>>
    private var locations: TreeDictionary<Card.ID, Location>

    public var cardLocations: [Card.ID: Location] { Dictionary(uniqueKeysWithValues: locations.lazy.map { ($0.key, $0.value) }) }

    public init?(_ columns: [BoardColumn<ID, Card>]) {
        let identified = IdentifiedArray(columns, uniquingIDsWith: { first, _ in first })
        let pairs = columns.enumerated().flatMap { column, entry in entry.cards.enumerated().map { row, card in (card.id, Location(column: column, row: row)) } }
        let locations = TreeDictionary(pairs, uniquingKeysWith: { first, _ in first })
        switch (identified.count == columns.count, locations.count == pairs.count) {
        case (true, true):
            self.columns = identified
            self.locations = locations
        default: return nil
        }
    }

    // --- [QUERIES]

    public func location(of cardID: Card.ID) -> Location? { locations[cardID] }

    public func columnID(containing cardID: Card.ID) -> ID? { locations[cardID].map { location in columns[location.column].id } }

    public func isEmptyColumn(_ id: ID) -> Bool { columns[id: id]?.cards.isEmpty == true }

    func neighbor(of card: Card.ID, toward movement: RovingDelta) -> (card: Card.ID, column: ID)? {
        locations[card].flatMap { source in
            let lastRow = columns[source.column].cards.count - 1
            let destination: (column: Int, row: Int)? =
                switch movement {
                case .up: (source.column, max(0, source.row - 1))
                case .down: (source.column, min(lastRow, source.row + 1))
                case .home: (source.column, 0)
                case .end: (source.column, lastRow)
                case .left, .right:
                    {
                        let step = movement == .left ? -1 : 1
                        return stride(from: source.column + step, to: step < 0 ? columns.startIndex - 1 : columns.endIndex, by: step).first { !columns[$0].cards.isEmpty }.map { index in
                            (index, min(source.row, columns[index].cards.count - 1))
                        }
                    }()
                case .pageUp, .pageDown: nil
                }
            return destination.map { index, row in (columns[index].cards[row].id, columns[index].id) }
        }
    }

    public func destination(_ direction: BoardDirection, for cardID: Card.ID) -> ReorderDifference<Card.ID, ID>.Destination? {
        locations[cardID].flatMap { source in
            let sourceCount = columns[source.column].cards.count
            let target: (column: Int, row: Int)? =
                switch direction {
                case .up: source.row > 0 ? (source.column, source.row - 1) : nil
                case .down: source.row < sourceCount - 1 ? (source.column, source.row + 2) : nil
                case .previous: (source.column - 1, source.row)
                case .next: (source.column + 1, source.row)
                }
            return target.flatMap { target -> ReorderDifference<Card.ID, ID>.Destination? in
                switch columns.indices.contains(target.column) {
                case false: return nil
                case true:
                    let column = columns[target.column]
                    let position: ReorderDifference<Card.ID, ID>.Destination.Position = column.cards.indices.contains(target.row) ? .before(column.cards[target.row].id) : .end
                    return ReorderDifference<Card.ID, ID>.Destination(position: position, collectionID: column.id)
                }
            }
        }
    }

    // --- [TRANSITIONS]

    func plan(_ direction: BoardDirection, moving cardID: Card.ID, allows: (Card, ID, ID) -> Bool) -> Move? { destination(direction, for: cardID).flatMap { plan([cardID], to: $0, allows: allows) } }

    public func plan(_ ids: [Card.ID], to destination: ReorderDifference<Card.ID, ID>.Destination, allows: (Card, ID, ID) -> Bool = { _, _, _ in true }) -> Move? {
        let moving = Set(ids)
        let sources = ids.compactMap { locations[$0] }
        let target = columns.index(id: destination.collectionID)
        let row = target.flatMap { target in
            switch destination.position {
            case .before(let anchorID): moving.contains(anchorID) ? nil : locations[anchorID].flatMap { anchor in anchor.column == target ? anchor.row : nil }
            case .end: columns[target].cards.endIndex
            }
        }
        switch (ids.isEmpty || moving.count != ids.count || sources.count != ids.count, target, row) {
        case (false, let target?, let row?):
            let column = columns[target]
            let arrivals = sources.count { source in source.column != target }
            let fits = arrivals == 0 || (column.capacity.map { capacity in column.cards.count <= capacity && arrivals <= capacity - column.cards.count } ?? true)
            let permitted =
                fits
                && sources.allSatisfy { source in
                    let column = columns[source.column]
                    return allows(column.cards[source.row], column.id, destination.collectionID)
                }
            return permitted
                ? Move(
                    cards: ids, target: destination, sourceColumns: sources.map { source in columns[source.column].id }, sources: sources,
                    destination: Location(column: target, row: row - sources.count { source in source.column == target && source.row < row })) : nil
        default: return nil
        }
    }

    public func applying(_ move: Move) -> Self {
        switch move.changesOrder && plan(move.cards, to: move.target) == move {
        case true:
            var updated = self
            let removals = Dictionary(grouping: move.sources, by: \.column)
            let incoming = move.sources.map { source in columns[source.column].cards[source.row] }
            removals.forEach { column, sources in updated.columns[column].cards.remove(atOffsets: IndexSet(sources.map(\.row))) }
            updated.columns[move.destination.column].cards.insert(contentsOf: incoming, at: move.destination.row)

            let affected = Set(removals.keys).union([move.destination.column])
            let updatedLocations = affected.flatMap { column in updated.columns[column].cards.enumerated().map { row, card in (card.id, Location(column: column, row: row)) } }
            updated.locations.merge(updatedLocations) { _, new in new }
            return updated
        case false: return self
        }
    }
}

extension BoardSnapshot: Sendable where Card: Sendable {}
