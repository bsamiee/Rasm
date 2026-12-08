import Foundation
public import SwiftUI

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
        self.capacity = capacity
    }
}

extension BoardColumn: Sendable where Card: Sendable {}

public struct CollectionBoard<ColumnID: Hashable & Sendable, Card: Identifiable, CardContent: View, Footer: View>: View
where Card.ID: Sendable {
    // --- [CONFIGURATION]
    private typealias Board = BoardSnapshot<ColumnID, Card>

    @Binding private var board: BoardSnapshot<ColumnID, Card>
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPreference) private var motionPreference
    @FocusState private var focusedCard: FocusTarget?
    @Namespace private var dropSpace
    @State private var columnBounds: [ColumnID: CGRect] = [:]
    @State private var pendingFocus: FocusTarget?

    private let columnWidth: CGFloat
    private let canMove: (Card, ColumnID, ColumnID) -> Bool
    private let onMove: (Card, ColumnID, ColumnID) -> Void
    private let card: (Card) -> CardContent
    private let footer: (BoardColumn<ColumnID, Card>) -> Footer

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>,
        columnWidth: CGFloat = 220,
        canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: @escaping (Card, ColumnID, ColumnID) -> Void = { _, _, _ in },
        @ViewBuilder card: @escaping (Card) -> CardContent,
        @ViewBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer,
    ) {
        _board = board
        self.columnWidth = columnWidth
        self.canMove = canMove
        self.onMove = onMove
        self.card = card
        self.footer = footer
    }

    // --- [COLUMNS]
    public var body: some View {
        let snapshot = board
        let staleFocus = pendingFocus.map { target in snapshot.columnID(containing: target.card) != target.column } ?? false

        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: theme.metrics.itemSpacing) {
                ForEach(snapshot.columns) { column in
                    columnView(column, in: snapshot)
                }
            }
            .contentShape(.interaction, .rect)
            .coordinateSpace(.named(dropSpace))
            .reorderContainer(for: ReorderCard.self, in: ColumnID.self) { difference in
                let current = board
                guard let ids = cardIDs(difference.sources),
                    let target = boardDestination(difference.destination),
                    let plan = current.plan(ids, to: target, allows: canMove)
                else { return }
                apply(plan, in: current)
            }
            .dropConfiguration(dropConfiguration)
        }
        .onChange(of: staleFocus) { _, stale in
            if stale { pendingFocus = nil }
        }
        .onChange(of: focusedCard) { _, target in
            if let target, target != pendingFocus { pendingFocus = nil }
        }
        .onDisappear { pendingFocus = nil }
    }

    private func columnView(_ column: BoardColumn<ColumnID, Card>, in board: Board) -> some View {
        let isEmpty = column.cards.isEmpty
        return VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
            HStack {
                column.title
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let capacity = column.capacity {
                    Text("\(column.cards.count) / \(capacity)", bundle: .module)
                        .foregroundStyle(column.cards.count >= capacity ? theme.colors[.warning] : theme.colors.secondary)
                        .accessibilityLabel(Text("\(column.cards.count) cards, capacity \(capacity)", bundle: .module))
                } else {
                    Text(column.cards.count, format: .number)
                        .foregroundStyle(theme.colors.secondary)
                        .accessibilityLabel(Text("\(column.cards.count) cards", bundle: .module))
                }
            }
            .monospacedDigit()
            VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
                if isEmpty {
                    Text("No cards", bundle: .module)
                        .foregroundStyle(theme.colors.secondary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                ForEach(
                    column.cards.lazy.map { [dropSpace] item in
                        ReorderCard(id: ReorderCard.ID(board: dropSpace, card: item.id), value: item)
                    }
                ) { item in
                    cardView(item.value, column: column.id, in: board)
                }
                .reorderable(collectionID: column.id)
            }
            footer(column)
        }
        .padding(theme.metrics.contentPadding ?? 8)
        .frame(width: columnWidth)
        .background(theme.colors.surface, in: theme.metrics.surfaceShape)
        .onGeometryChange(for: CGRect?.self) { [dropSpace] geometry in
            isEmpty ? geometry.frame(in: .named(dropSpace)) : nil
        } action: { bounds in
            columnBounds[column.id] = bounds
        }
        .onDisappear { _ = columnBounds.removeValue(forKey: column.id) }
    }

    // --- [DROPS]
    private struct ReorderCard: Identifiable {
        struct ID: Hashable, Sendable {
            let board: Namespace.ID
            let card: Card.ID
        }

        let id: ID
        let value: Card
    }

    private typealias ReorderDestination = ReorderDifference<ReorderCard.ID, ColumnID>.Destination

    private func cardIDs(_ ids: [ReorderCard.ID]) -> [Card.ID]? {
        guard !ids.isEmpty, ids.allSatisfy({ id in id.board == dropSpace }) else { return nil }
        return ids.map(\.card)
    }

    private func boardDestination(_ destination: ReorderDestination) -> Board.Destination? {
        switch destination.position {
            case .before(let id):
                guard id.board == dropSpace else { return nil }
                return Board.Destination(position: .before(id.card), collectionID: destination.collectionID)
            case .end:
                return Board.Destination(position: .end, collectionID: destination.collectionID)
        }
    }

    private func dropConfiguration(_ session: DropSession) -> DropConfiguration {
        guard session.suggestedOperations.contains(.move),
            let local = session.localSession,
            let ids = cardIDs(local.draggedItemIDs(for: ReorderCard.ID.self))
        else { return DropConfiguration(operation: .forbidden) }
        let snapshot = board
        if let target = session.reorderDestination(for: ReorderCard.self, in: ColumnID.self) {
            let move = boardDestination(target).flatMap { destination in snapshot.plan(ids, to: destination, allows: canMove) }
            return DropConfiguration(operation: move == nil ? .forbidden : .move)
        }
        let emptyColumn = columnBounds.first { id, bounds in
            bounds.contains(session.location) && snapshot.isEmptyColumn(id)
        }
        guard let (column, _) = emptyColumn else {
            return DropConfiguration(operation: .forbidden)
        }
        let target = Board.Destination(position: .end, collectionID: column)
        guard snapshot.plan(ids, to: target, allows: canMove) != nil else {
            return DropConfiguration(operation: .forbidden)
        }
        return DropConfiguration(operation: .move, destination: ReorderDestination(position: .end, collectionID: column))
    }

    // --- [COMMANDS]
    private func cardView(_ item: Card, column: ColumnID, in board: Board) -> some View {
        let focus = FocusTarget(card: item.id, column: column)
        let forward = layoutDirection == .leftToRight
        return card(item)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .focusable()
            .focused($focusedCard, equals: focus)
            .onAppear {
                if pendingFocus == focus {
                    focusedCard = focus
                    pendingFocus = nil
                }
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.option, .command, .shift, .control]) == .option else { return .ignored }
                let direction: BoardDirection =
                    switch press.key {
                        case .upArrow: .up
                        case .downArrow: .down
                        case .leftArrow: forward ? .previous : .next
                        default: forward ? .next : .previous
                    }
                return move(focus, direction) ? .handled : .ignored
            }
            .accessibilityActions {
                ForEach(BoardDirection.allCases, id: \.self) { direction in
                    if let target = board.destination(direction, for: item.id),
                        board.plan([item.id], to: target, allows: canMove) != nil
                    {
                        Button {
                            _ = move(focus, direction)
                        } label: {
                            Text(direction.label)
                        }
                    }
                }
            }
    }

    private func move(_ source: FocusTarget, _ direction: BoardDirection) -> Bool {
        let snapshot = board
        guard snapshot.columnID(containing: source.card) == source.column,
            let target = snapshot.destination(direction, for: source.card),
            let plan = snapshot.plan([source.card], to: target, allows: canMove)
        else { return false }
        return apply(plan, in: snapshot)
    }

    // --- [MOVEMENT]
    private struct FocusTarget: Hashable {
        let card: Card.ID
        let column: ColumnID
    }

    @discardableResult
    private func apply(_ plan: Board.Move, in snapshot: Board) -> Bool {
        guard plan.changesOrder else { return false }
        let target = snapshot.columns[plan.destination.column].id
        let focus = focusedCard
        let update = snapshot.applying(plan)
        var transaction = Transaction(animation: motionPreference == .system ? .smooth : nil)
        transaction.disablesAnimations = motionPreference == .disabled
        withTransaction(transaction) { board = update }

        let accepted = board
        let landed = plan.sources.enumerated().allSatisfy { offset, source in
            let card = snapshot.columns[source.column].cards[source.row]
            guard let location = accepted.cardLocations[card.id] else { return false }
            return accepted.columns[location.column].id == target && location.row == plan.destination.row + offset
        }
        guard landed else { return false }

        if let focusedCard = focus, let source = snapshot.cardLocations[focusedCard.card],
            snapshot.columns[source.column].id == focusedCard.column,
            source.column != plan.destination.column, plan.sources.contains(source)
        {
            pendingFocus = FocusTarget(card: focusedCard.card, column: target)
        }
        for source in plan.sources where source.column != plan.destination.column {
            let column = snapshot.columns[source.column]
            onMove(column.cards[source.row], column.id, target)
        }
        return true
    }
}

extension CollectionBoard where Footer == EmptyView {
    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>,
        columnWidth: CGFloat = 220,
        canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: @escaping (Card, ColumnID, ColumnID) -> Void = { _, _, _ in },
        @ViewBuilder card: @escaping (Card) -> CardContent,
    ) {
        self.init(board: board, columnWidth: columnWidth, canMove: canMove, onMove: onMove, card: card) { _ in
            EmptyView()
        }
    }
}

private enum BoardDirection: CaseIterable, Hashable {
    case up
    case down
    case previous
    case next

    var label: LocalizedStringResource {
        switch self {
            case .up: .moveUp
            case .down: .moveDown
            case .previous: .moveToPreviousColumn
            case .next: .moveToNextColumn
        }
    }
}

public struct BoardSnapshot<ID: Hashable & Sendable, Card: Identifiable> where Card.ID: Sendable {
    // --- [IDENTITY]
    public enum InvalidIdentity: Error {
        case duplicateColumn(ID)
        case duplicateCard(Card.ID)
    }

    fileprivate struct Location: Equatable, Sendable {
        let column: Int
        let row: Int
    }

    public private(set) var columns: [BoardColumn<ID, Card>]
    fileprivate private(set) var cardLocations: [Card.ID: Location]
    private let columnOffsets: [ID: Int]

    public init(_ columns: [BoardColumn<ID, Card>]) throws(InvalidIdentity) {
        var columnOffsets: [ID: Int] = [:]
        var cardLocations: [Card.ID: Location] = [:]
        for (offset, column) in columns.enumerated() {
            guard columnOffsets.updateValue(offset, forKey: column.id) == nil else { throw .duplicateColumn(column.id) }
            for (row, card) in column.cards.enumerated() {
                let location = Location(column: offset, row: row)
                guard cardLocations.updateValue(location, forKey: card.id) == nil else { throw .duplicateCard(card.id) }
            }
        }
        self.columns = columns
        self.columnOffsets = columnOffsets
        self.cardLocations = cardLocations
    }

    fileprivate func columnID(containing id: Card.ID) -> ID? {
        cardLocations[id].map { location in columns[location.column].id }
    }

    fileprivate func isEmptyColumn(_ id: ID) -> Bool {
        columnOffsets[id].map { columns[$0].cards.isEmpty } == true
    }

    // --- [DESTINATION]
    fileprivate typealias Destination = ReorderDifference<Card.ID, ID>.Destination

    fileprivate func destination(_ direction: BoardDirection, for id: Card.ID) -> Destination? {
        guard let source = cardLocations[id] else { return nil }
        let column: Int
        let row: Int
        switch direction {
            case .up:
                guard source.row > 0 else { return nil }
                column = source.column
                row = source.row - 1
            case .down:
                guard source.row < columns[source.column].cards.count - 1 else { return nil }
                column = source.column
                row = source.row + 2
            case .previous, .next:
                column = source.column + (direction == .previous ? -1 : 1)
                row = source.row
        }
        guard columns.indices.contains(column) else { return nil }
        let target = columns[column]
        let position = target.cards.indices.contains(row) ? Destination.Position.before(target.cards[row].id) : .end
        return Destination(position: position, collectionID: target.id)
    }

    // --- [MOVEMENT]
    fileprivate struct Move {
        let sources: [Location]
        let destination: Location

        var changesOrder: Bool {
            sources.enumerated().contains { offset, source in
                source.column != destination.column || source.row != destination.row + offset
            }
        }
    }

    fileprivate func plan(
        _ ids: [Card.ID],
        to destination: Destination,
        allows: (Card, ID, ID) -> Bool,
    ) -> Move? {
        guard !ids.isEmpty, let target = columnOffsets[destination.collectionID] else { return nil }
        let moving = Set(ids)
        guard moving.count == ids.count else { return nil }

        let targetRow: Int
        switch destination.position {
            case .before(let id):
                guard !moving.contains(id), let anchor = cardLocations[id], anchor.column == target else { return nil }
                targetRow = anchor.row
            case .end:
                targetRow = columns[target].cards.endIndex
        }

        let sources = ids.compactMap { id in cardLocations[id] }
        guard sources.count == ids.count else { return nil }
        for source in sources where source.column != target {
            let column = columns[source.column]
            guard allows(column.cards[source.row], column.id, destination.collectionID) else { return nil }
        }
        let removedBeforeTarget = sources.count { source in source.column == target && source.row < targetRow }
        return Move(sources: sources, destination: Location(column: target, row: targetRow - removedBeforeTarget))
    }

    fileprivate func applying(_ move: Move) -> Self {
        var updated = self
        let removals = Dictionary(grouping: move.sources, by: \.column)
        for (column, sources) in removals {
            updated.columns[column].cards.remove(atOffsets: IndexSet(sources.map(\.row)))
        }
        let incoming = move.sources.map { source in columns[source.column].cards[source.row] }
        let target = move.destination.column
        updated.columns[target].cards.insert(contentsOf: incoming, at: move.destination.row)
        for column in Set(removals.keys).union([target]) {
            for (row, card) in updated.columns[column].cards.enumerated() {
                updated.cardLocations[card.id] = Location(column: column, row: row)
            }
        }
        return updated
    }
}

extension BoardSnapshot: Sendable where Card: Sendable {}
