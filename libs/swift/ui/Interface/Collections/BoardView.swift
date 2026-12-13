internal import Foundation
internal import IdentifiedCollections
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct BoardView<ColumnID: Hashable & Sendable, Card: Identifiable, CardContent: View, Footer: View, Accessory: View>: View where Card.ID: Sendable {
    // --- [STATE]

    private struct FocusTarget: Hashable {
        let card: Card.ID
        let column: ColumnID
    }

    @Binding private var board: BoardSnapshot<ColumnID, Card>
    private let columnWidth: CGFloat
    private let canMove: (Card, ColumnID, ColumnID) -> Bool
    private let onMove: (@MainActor (Card, ColumnID, ColumnID) -> Void)?
    private let onOpen: (@MainActor (Card) -> Void)?
    private let cardContent: (Card) -> CardContent
    private let footer: (BoardColumn<ColumnID, Card>) -> Footer
    private let accessory: (BoardColumn<ColumnID, Card>) -> Accessory

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focusedCard: FocusTarget?
    @State private var pendingFocus: FocusTarget?
    @State private var position = ScrollPosition(idType: ColumnID.self)

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>, columnWidth: CGFloat = 240, canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: (@MainActor (Card, ColumnID, ColumnID) -> Void)? = nil, onOpen: (@MainActor (Card) -> Void)? = nil, @ContentBuilder card: @escaping (Card) -> CardContent,
        @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer, @ContentBuilder accessory: @escaping (BoardColumn<ColumnID, Card>) -> Accessory
    ) {
        _board = board
        self.columnWidth = columnWidth.isFinite && columnWidth > 0 ? columnWidth : 240
        self.canMove = canMove
        self.onMove = onMove
        self.onOpen = onOpen
        cardContent = card
        self.footer = footer
        self.accessory = accessory
    }

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>, columnWidth: CGFloat = 240, canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: (@MainActor (Card, ColumnID, ColumnID) -> Void)? = nil, onOpen: (@MainActor (Card) -> Void)? = nil, @ContentBuilder card: @escaping (Card) -> CardContent,
        @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer
    ) where Accessory == EmptyView { self.init(board: board, columnWidth: columnWidth, canMove: canMove, onMove: onMove, onOpen: onOpen, card: card, footer: footer) { _ in EmptyView() } }

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>, columnWidth: CGFloat = 240, canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: (@MainActor (Card, ColumnID, ColumnID) -> Void)? = nil, onOpen: (@MainActor (Card) -> Void)? = nil, @ContentBuilder card: @escaping (Card) -> CardContent
    ) where Footer == EmptyView, Accessory == EmptyView { self.init(board: board, columnWidth: columnWidth, canMove: canMove, onMove: onMove, onOpen: onOpen, card: card) { _ in EmptyView() } }

    // --- [BODY]

    public var body: some View {
        let snapshot = board

        ScrollView([.horizontal, .vertical]) {
            LazyHStack(alignment: .top, spacing: theme.spacing.md) { ForEach(snapshot.columns) { column in columnView(column, in: snapshot) } }.scrollTargetLayout().padding(
                theme.spacing.contentPadding
            ).reorderContainer(for: Card.self, in: ColumnID.self, isEnabled: isEnabled) { difference in
                let current = board
                current.plan(difference.sources, to: difference.destination, allows: canMove).map { _ = apply($0, in: current) }
            }
        }.scrollPosition($position).scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical]).onChange(
            of: pendingFocus.map { target in snapshot.columnID(containing: target.card) != target.column } ?? false
        ) { _, stale in pendingFocus = stale ? nil : pendingFocus }.onChange(of: focusedCard) { _, target in pendingFocus = target == nil || pendingFocus == target ? pendingFocus : nil }.onDisappear {
            pendingFocus = nil
        }
    }

    private func columnView(_ column: BoardColumn<ColumnID, Card>, in snapshot: BoardSnapshot<ColumnID, Card>) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            columnHeader(column)
            LazyVStack(alignment: .leading, spacing: theme.spacing.item) {
                ForEach(column.cards) { item in cardRow(item, in: column, snapshot: snapshot) }.reorderable(collectionID: column.id)
                column.cards.isEmpty
                    ? Text("No cards", bundle: .module).font(theme.typography.callout).foregroundStyle(theme.colors.secondary).frame(
                        maxWidth: .infinity, minHeight: theme.spacing.xxl + theme.spacing.xl) : nil
            }
            footer(column)
        }.padding(theme.spacing.contentPadding).frame(width: columnWidth, alignment: .topLeading).surface(.opaque(.raisedSurface), in: theme.surfaceShape(.panel)).accessibilityElement(
            children: .contain)
    }

    private func columnHeader(_ column: BoardColumn<ColumnID, Card>) -> some View {
        let count = column.cards.count
        return HStack(spacing: theme.spacing.xs) {
            column.tint.map { tint in Circle().fill(tint).frame(width: theme.spacing.sm, height: theme.spacing.sm).accessibilityHidden(true) }
            column.title.font(theme.typography.headline).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            switch column.capacity {
            case let capacity?:
                Text("\(count) / \(capacity)", bundle: .module).foregroundStyle(count >= capacity ? theme.colors.warning : theme.colors.secondary).accessibilityLabel(
                    Text("\(count) cards, capacity \(capacity)", bundle: .module))
            case nil: Text(count, format: .number).foregroundStyle(theme.colors.secondary).accessibilityLabel(Text("\(count) cards", bundle: .module))
            }
            accessory(column)
        }.font(theme.typography.caption).monospacedDigit()
    }

    private func cardRow(_ item: Card, in column: BoardColumn<ColumnID, Card>, snapshot: BoardSnapshot<ColumnID, Card>) -> some View {
        let target = FocusTarget(card: item.id, column: column.id)
        let actions = cardMoveActions(for: item.id, in: snapshot)
        let content = cardContent(item).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        return Group {
            switch isEnabled ? onOpen : nil {
            case let open?: content.onTapGesture { open(item) }.accessibilityAction(.default) { open(item) }
            case nil: content
            }
        }.focusable(isEnabled).focused($focusedCard, equals: target).focusEffectDisabled().focusVisibleRing(isFocused: focusedCard == target).onAppear {
            pendingFocus.flatMap { pending in pending == target ? pending : nil }.map { next in
                focusedCard = next
                pendingFocus = nil
            }
        }.onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return], phases: .down) { press in
            switch (isEnabled && focusedCard == target, press.key, press.modifiers, layoutDirection) {
            case (true, .upArrow, .option, _): move(item.id, .up) ? .handled : .ignored
            case (true, .downArrow, .option, _): move(item.id, .down) ? .handled : .ignored
            case (true, .leftArrow, .option, .leftToRight), (true, .rightArrow, .option, .rightToLeft): move(item.id, .previous) ? .handled : .ignored
            case (true, .rightArrow, .option, .leftToRight), (true, .leftArrow, .option, .rightToLeft): move(item.id, .next) ? .handled : .ignored
            case (true, .return, [], _):
                onOpen.map { open in
                    open(item)
                    return .handled
                } ?? .ignored
            default: .ignored
            }
        }.accessibilityActions { actions }.contextMenu { actions }
    }

    private func cardMoveActions(for cardID: Card.ID, in snapshot: BoardSnapshot<ColumnID, Card>) -> some View {
        let available = BoardDirection.allCases.filter { direction in snapshot.destination(direction, for: cardID).flatMap { snapshot.plan([cardID], to: $0, allows: canMove) }?.changesOrder == true }
        return ForEach(available, id: \.self) { direction in Button(direction.label) { _ = move(cardID, direction) } }
    }

    // --- [MOVEMENT]

    private func move(_ cardID: Card.ID, _ direction: BoardDirection) -> Bool {
        let snapshot = board
        let plan = snapshot.destination(direction, for: cardID).flatMap { snapshot.plan([cardID], to: $0, allows: canMove) }
        return plan.map { apply($0, in: snapshot) } ?? false
    }

    private func apply(_ plan: BoardSnapshot<ColumnID, Card>.Move, in snapshot: BoardSnapshot<ColumnID, Card>) -> Bool {
        (isEnabled && plan.changesOrder ? plan : nil).map { plan in
            let target = snapshot.columns[plan.destination.column].id
            let moved = plan.sources.map { source in snapshot.columns[source.column].cards[source.row] }
            let carriedFocus = focusedCard.flatMap { focus in moved.contains { card in card.id == focus.card } ? FocusTarget(card: focus.card, column: target) : nil }
            let updated = snapshot.applying(plan)
            let committed = withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) {
                board = updated
                let committed = moved.allSatisfy { card in board.cardLocations[card.id] == updated.cardLocations[card.id] && board.columnID(containing: card.id) == target }
                (committed ? carriedFocus : nil).map { next in
                    pendingFocus = focusedCard == next ? nil : next
                    focusedCard = next
                    position.scrollTo(id: target)
                }
                return committed
            }
            (committed ? onMove : nil).map { notify in zip(moved, plan.sourceColumns).forEach { card, source in notify(card, source, target) } }
            return committed
        } ?? false
    }
}
