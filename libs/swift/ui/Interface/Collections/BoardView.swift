internal import Foundation
internal import IdentifiedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct BoardStyle: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var columnWidth: CGFloat

    public init(columnWidth: CGFloat = 240) { self.columnWidth = columnWidth.isFinite && columnWidth > 0 ? columnWidth : 240 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var boardStyle: BoardStyle = .standard }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct BoardView<ColumnID: Hashable & Sendable, Card: Identifiable, CardContent: View, Footer: View, Accessory: View>: View where Card.ID: Sendable {
    // --- [STATE]

    private struct FocusTarget: Hashable {
        let card: Card.ID
        let column: ColumnID
    }

    @Binding private var board: BoardSnapshot<ColumnID, Card>
    private let columnWidth: CGFloat?
    private let canMove: (Card, ColumnID, ColumnID) -> Bool
    private let onMove: (@MainActor (Card, ColumnID, ColumnID) -> Void)?
    private let onOpen: (@MainActor (Card) -> Void)?
    private let cardContent: (Card) -> CardContent
    private let footer: (BoardColumn<ColumnID, Card>) -> Footer
    private let accessory: (BoardColumn<ColumnID, Card>) -> Accessory

    @Environment(\.theme) private var theme
    @Environment(\.boardStyle) private var boardStyle
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focusedCard: FocusTarget?
    @State private var pendingFocus: FocusTarget?
    @State private var position = ScrollPosition(idType: ColumnID.self)

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>, columnWidth: CGFloat? = nil, canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: (@MainActor (Card, ColumnID, ColumnID) -> Void)? = nil, onOpen: (@MainActor (Card) -> Void)? = nil, @ContentBuilder card: @escaping (Card) -> CardContent,
        @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer, @ContentBuilder accessory: @escaping (BoardColumn<ColumnID, Card>) -> Accessory
    ) {
        _board = board
        self.columnWidth = columnWidth.flatMap { width in width.isFinite && width > 0 ? width : nil }
        self.canMove = canMove
        self.onMove = onMove
        self.onOpen = onOpen
        cardContent = card
        self.footer = footer
        self.accessory = accessory
    }

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>, columnWidth: CGFloat? = nil, canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
        onMove: (@MainActor (Card, ColumnID, ColumnID) -> Void)? = nil, onOpen: (@MainActor (Card) -> Void)? = nil, @ContentBuilder card: @escaping (Card) -> CardContent,
        @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer
    ) where Accessory == EmptyView { self.init(board: board, columnWidth: columnWidth, canMove: canMove, onMove: onMove, onOpen: onOpen, card: card, footer: footer) { _ in EmptyView() } }

    public init(
        board: Binding<BoardSnapshot<ColumnID, Card>>, columnWidth: CGFloat? = nil, canMove: @escaping (Card, ColumnID, ColumnID) -> Bool = { _, _, _ in true },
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
                switch current.plan(difference.sources, to: difference.destination, allows: canMove) {
                case let planned?: _ = apply(planned, in: current)
                case nil: break
                }
            }
        }.concentricScrollIndicators(edges: .all).scrollPosition($position).scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical]).onChange(
            of: snapshot.columns.flatMap { column in column.cards.map { card in FocusTarget(card: card.id, column: column.id) } }
        ) { previous, current in
            switch focusedCard {
            case let currentFocus? where !current.contains(currentFocus):
                let relocated = snapshot.columnID(containing: currentFocus.card).map { FocusTarget(card: currentFocus.card, column: $0) }
                let reconciled = relocated ?? RovingFocus.reconcile(in: current, current: currentFocus, previousOrder: previous)
                focusedCard = reconciled
                pendingFocus = reconciled
            default: break
            }
        }.onChange(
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
        }.padding(theme.spacing.contentPadding).frame(width: columnWidth ?? boardStyle.columnWidth, alignment: .topLeading).surface(.opaque(.raisedSurface), in: theme.surfaceShape(.panel))
            .accessibilityElement(children: .contain)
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
            switch pendingFocus {
            case let next? where next == target:
                focusedCard = next
                pendingFocus = nil
            default: break
            }
        }.onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, .return], phases: [.down, .repeat]) { press in
            switch (isEnabled && focusedCard == target, press.key, press.modifiers, layoutDirection, onOpen) {
            case (true, .upArrow, .option, _, _): return move(item.id, .up) ? .handled : .ignored
            case (true, .downArrow, .option, _, _): return move(item.id, .down) ? .handled : .ignored
            case (true, .leftArrow, .option, .leftToRight, _), (true, .rightArrow, .option, .rightToLeft, _): return move(item.id, .previous) ? .handled : .ignored
            case (true, .rightArrow, .option, .leftToRight, _), (true, .leftArrow, .option, .rightToLeft, _): return move(item.id, .next) ? .handled : .ignored
            case (true, .upArrow, [], _, _): return moveFocus(from: target, delta: .up, in: snapshot) ? .handled : .ignored
            case (true, .downArrow, [], _, _): return moveFocus(from: target, delta: .down, in: snapshot) ? .handled : .ignored
            case (true, .leftArrow, [], .leftToRight, _), (true, .rightArrow, [], .rightToLeft, _): return moveFocus(from: target, delta: .left, in: snapshot) ? .handled : .ignored
            case (true, .rightArrow, [], .leftToRight, _), (true, .leftArrow, [], .rightToLeft, _): return moveFocus(from: target, delta: .right, in: snapshot) ? .handled : .ignored
            case (true, .home, [], _, _): return moveFocus(from: target, delta: .home, in: snapshot) ? .handled : .ignored
            case (true, .end, [], _, _): return moveFocus(from: target, delta: .end, in: snapshot) ? .handled : .ignored
            case (true, .return, [], _, let open?):
                open(item)
                return .handled
            default: return .ignored
            }
        }.accessibilityActions { actions }.contextMenu { actions }
    }

    private func cardMoveActions(for cardID: Card.ID, in snapshot: BoardSnapshot<ColumnID, Card>) -> some View {
        let available = BoardDirection.allCases.filter { direction in snapshot.destination(direction, for: cardID).flatMap { snapshot.plan([cardID], to: $0, allows: canMove) }?.changesOrder == true }
        return ForEach(available, id: \.self) { direction in Button(direction.label) { _ = move(cardID, direction) } }
    }

    // --- [MOVEMENT]

    private func moveFocus(from current: FocusTarget, delta: RovingDelta, in snapshot: BoardSnapshot<ColumnID, Card>) -> Bool {
        let nonEmpty = snapshot.columns.filter { column in !column.cards.isEmpty }
        let location: (columnIndex: Int, rowIndex: Int)? = nonEmpty.enumerated().compactMap { columnIndex, column in
            column.id == current.column ? column.cards.firstIndex { $0.id == current.card }.map { (columnIndex, $0) } : nil
        }.first
        let nextTarget: FocusTarget? =
            switch (location, delta) {
            case (let loc?, .up):
                RovingFocus.step(in: nonEmpty[loc.columnIndex].cards.map(\.id), current: current.card, offset: -1, boundary: .clamp).map { FocusTarget(card: $0, column: current.column) }
            case (let loc?, .down):
                RovingFocus.step(in: nonEmpty[loc.columnIndex].cards.map(\.id), current: current.card, offset: 1, boundary: .clamp).map { FocusTarget(card: $0, column: current.column) }
            case (let loc?, .home): nonEmpty[loc.columnIndex].cards.first.map { FocusTarget(card: $0.id, column: current.column) }
            case (let loc?, .end): nonEmpty[loc.columnIndex].cards.last.map { FocusTarget(card: $0.id, column: current.column) }
            case (let loc?, .left):
                loc.columnIndex > 0
                    ? {
                        let column = nonEmpty[loc.columnIndex - 1]
                        return FocusTarget(card: column.cards[min(loc.rowIndex, column.cards.count - 1)].id, column: column.id)
                    }() : nil
            case (let loc?, .right):
                loc.columnIndex + 1 < nonEmpty.count
                    ? {
                        let column = nonEmpty[loc.columnIndex + 1]
                        return FocusTarget(card: column.cards[min(loc.rowIndex, column.cards.count - 1)].id, column: column.id)
                    }() : nil
            default: nil
            }
        switch nextTarget {
        case let next? where next != current:
            pendingFocus = next
            focusedCard = next
            position.scrollTo(id: next.column)
            return true
        default: return false
        }
    }

    private func move(_ cardID: Card.ID, _ direction: BoardDirection) -> Bool {
        let snapshot = board
        let plan = snapshot.destination(direction, for: cardID).flatMap { snapshot.plan([cardID], to: $0, allows: canMove) }
        return switch plan {
        case let plan?: apply(plan, in: snapshot)
        case nil: false
        }
    }

    private func apply(_ plan: BoardSnapshot<ColumnID, Card>.Move, in snapshot: BoardSnapshot<ColumnID, Card>) -> Bool {
        switch (isEnabled, plan.changesOrder) {
        case (true, true):
            let target = snapshot.columns[plan.destination.column].id
            let moved = plan.sources.map { source in snapshot.columns[source.column].cards[source.row] }
            let carriedFocus = focusedCard.flatMap { focus in moved.contains { card in card.id == focus.card } ? FocusTarget(card: focus.card, column: target) : nil }
            let updated = snapshot.applying(plan)
            let committed = withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) {
                board = updated
                let committed = moved.allSatisfy { card in board.location(of: card.id) == updated.location(of: card.id) && board.columnID(containing: card.id) == target }
                switch (committed, carriedFocus) {
                case (true, let next?):
                    pendingFocus = focusedCard == next ? nil : next
                    focusedCard = next
                    position.scrollTo(id: target)
                default: break
                }
                return committed
            }
            switch (committed, onMove) {
            case (true, let notify?): zip(moved, plan.sourceColumns).forEach { card, source in notify(card, source, target) }
            default: break
            }
            return committed
        default: return false
        }
    }
}
