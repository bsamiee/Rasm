internal import Appearance
internal import Foundation
internal import Interaction
internal import Motion
internal import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct BoardView<ColumnID: Hashable & Sendable, Card: Identifiable, CardContent: View, Footer: View>: View
where Card.ID: Hashable & Sendable {
    // --- [STATE]

    private struct FocusTarget: Hashable {
        let card: Card.ID
        let column: ColumnID
    }

    @Binding private var board: BoardSnapshot<ColumnID, Card>
    private let columnWidth: CGFloat
    private let canMove: (Card, ColumnID, ColumnID) -> Bool
    private let onMove: @MainActor (Card, ColumnID, ColumnID) -> Void
    private let cardContent: (Card) -> CardContent
    private let footer: (BoardColumn<ColumnID, Card>) -> Footer

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @FocusState private var focusedCard: FocusTarget?
    @State private var pendingFocus: FocusTarget?

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>,
        columnWidth: CGFloat = 240,
        canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: @escaping @MainActor (Card, ColumnID, ColumnID) -> Void = { _, _, _ in },
        @ContentBuilder card: @escaping (Card) -> CardContent,
        @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer,
    ) {
        _board = board
        self.columnWidth = columnWidth.isFinite && columnWidth > 0 ? columnWidth : 240
        self.canMove = canMove
        self.onMove = onMove
        self.cardContent = card
        self.footer = footer
    }

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>,
        columnWidth: CGFloat = 240,
        canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: @escaping @MainActor (Card, ColumnID, ColumnID) -> Void = { _, _, _ in },
        @ContentBuilder card: @escaping (Card) -> CardContent,
    ) where Footer == EmptyView {
        self.init(
            board: board,
            columnWidth: columnWidth,
            canMove: canMove,
            onMove: onMove,
            card: card,
            footer: { _ in EmptyView() },
        )
    }

    // --- [BODY]

    public var body: some View {
        let snapshot = board
        let staleFocus = pendingFocus.map { target in snapshot.columnID(containing: target.card) != target.column } ?? false

        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: theme.spacing.md) {
                ForEach(snapshot.columns) { column in
                    columnView(column, in: snapshot)
                }
            }
            .padding(theme.spacing.contentPadding)
            .reorderContainer(for: Card.self, in: ColumnID.self) { difference in
                let current = board
                guard let plan = current.plan(difference.sources, to: difference.destination, allows: canMove) else {
                    return
                }
                apply(plan, in: current)
            }
        }
        .onChange(of: staleFocus) { _, stale in
            if stale { pendingFocus = nil }
        }
        .onChange(of: focusedCard) { _, target in
            if let target, target != pendingFocus { pendingFocus = nil }
        }
        .onDisappear { pendingFocus = nil }
        .trackFocusModality()
    }

    private func columnView(_ column: BoardColumn<ColumnID, Card>, in snapshot: BoardSnapshot<ColumnID, Card>) -> some View {
        let outline = theme.radii.concentricShape(tier: .panel)
        return VStack(alignment: .leading, spacing: theme.spacing.item) {
            columnHeader(column)
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                ForEach(column.cards) { item in
                    cardRow(item, in: column, snapshot: snapshot)
                }
                .reorderable(collectionID: column.id)
                if column.cards.isEmpty {
                    Text("No cards", bundle: .module)
                        .font(theme.typography.callout)
                        .foregroundStyle(theme.colors.secondary)
                        .frame(maxWidth: .infinity, minHeight: theme.spacing.xxl + theme.spacing.xl)
                }
            }
            footer(column)
        }
        .padding(theme.spacing.contentPadding)
        .frame(width: columnWidth, alignment: .topLeading)
        .surface(.opaque(.raisedSurface), in: outline)
        .accessibilityElement(children: .contain)
    }

    private func columnHeader(_ column: BoardColumn<ColumnID, Card>) -> some View {
        HStack {
            column.title
                .font(theme.typography.headline)
                .foregroundStyle(theme.colors.primary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let capacity = column.capacity {
                Text("\(column.cards.count) / \(capacity)", bundle: .module)
                    .font(theme.typography.caption)
                    .foregroundStyle(!column.cards.isEmpty && column.cards.count >= capacity ? theme.colors.warning : theme.colors.secondary)
                    .accessibilityLabel(Text("\(column.cards.count) cards, capacity \(capacity)", bundle: .module))
            } else {
                Text(column.cards.count, format: .number)
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors.secondary)
                    .accessibilityLabel(Text("\(column.cards.count) cards", bundle: .module))
            }
        }
        .monospacedDigit()
    }

    private func cardRow(
        _ item: Card,
        in column: BoardColumn<ColumnID, Card>,
        snapshot: BoardSnapshot<ColumnID, Card>,
    ) -> some View {
        let target = FocusTarget(card: item.id, column: column.id)
        let actions = cardMoveActions(for: item.id, in: snapshot)
        return cardContent(item)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusable()
            .focused($focusedCard, equals: target)
            .focusEffectDisabled()
            .focusVisibleRing(isFocused: focusedCard == target)
            .onAppear {
                if pendingFocus == target {
                    focusedCard = target
                    pendingFocus = nil
                }
            }
            .accessibilityActions { actions }
            .contextMenu { actions }
    }

    private func cardMoveActions(for cardID: Card.ID, in snapshot: BoardSnapshot<ColumnID, Card>) -> some View {
        let directions = BoardDirection.allCases.filter { direction in
            snapshot.destination(direction, for: cardID).flatMap { destination in
                snapshot.plan([cardID], to: destination, allows: canMove)
            } != nil
        }
        return ForEach(directions, id: \.self) { direction in
            Button(direction.label) {
                move(cardID, direction)
            }
        }
    }

    // --- [MUTATIONS]

    private func move(_ cardID: Card.ID, _ direction: BoardDirection) {
        let snapshot = board
        guard let destination = snapshot.destination(direction, for: cardID),
            let plan = snapshot.plan([cardID], to: destination, allows: canMove),
            plan.changesOrder
        else { return }
        let targetColumnID = snapshot.columnsByID.keys[plan.destination.column]
        apply(plan, in: snapshot)
        guard board.columnID(containing: cardID) == targetColumnID else { return }
        let nextTarget = FocusTarget(card: cardID, column: targetColumnID)
        pendingFocus = nextTarget
        focusedCard = nextTarget
    }

    private func apply(_ plan: BoardSnapshot<ColumnID, Card>.Move, in snapshot: BoardSnapshot<ColumnID, Card>) {
        guard plan.changesOrder else { return }
        let columns = snapshot.columnsByID.values
        let targetColumnID = columns[plan.destination.column].id
        let movedCards = plan.sources.map { source in
            (
                card: columns[source.column].cards[source.row],
                sourceColumn: columns[source.column].id,
            )
        }
        let animation = theme.motion.animation(for: .snappy, policy: motionPolicy)
        withAnimation(animation) {
            board = snapshot.applying(plan)
        }
        for moved in movedCards {
            onMove(moved.card, moved.sourceColumn, targetColumnID)
        }
    }
}
