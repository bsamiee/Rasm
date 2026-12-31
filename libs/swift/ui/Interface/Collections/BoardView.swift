internal import Accessibility
internal import AppKit
internal import Color
internal import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BoardMetrics: Codable, Hashable, Sendable {
    public var columnWidth: CGFloat = 240
    public var emptyColumnHeight: CGFloat = 56
    public var markDiameter: CGFloat = 8
}

@MemberwiseInit(.public) public struct BoardActions<ColumnID: Hashable & Sendable, Card: Identifiable>: ~Sendable where Card.ID: Sendable {
    public var allows: (_ card: Card, _ from: ColumnID, _ to: ColumnID) -> Bool = { _, _, _ in true }
    public var open: ((Card) -> Void)? = nil
    public var onMove: (([Card.ID], ReorderDifference<Card.ID, ColumnID>.Destination) -> Void)? = nil
    public var onDelete: ((Set<Card.ID>) -> Void)? = nil
}

public struct BoardView<ColumnID: Hashable & Sendable, Card: Identifiable, CardContent: View, Footer: View, Accessory: View>: View where Card.ID: Sendable {
    private struct Focus: Equatable {
        let card: Card.ID
        let place: Board<ColumnID, Card>.Location?
    }

    @Binding private var board: Board<ColumnID, Card>

    private let selection: Binding<Set<Card.ID>>?
    private let actions: BoardActions<ColumnID, Card>
    private let content: (Card) -> CardContent
    private let footer: (BoardColumn<ColumnID, Card>) -> Footer
    private let accessory: (BoardColumn<ColumnID, Card>) -> Accessory

    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled

    @FocusState private var focused: Card.ID?

    @State private var position = ScrollPosition(idType: ColumnID.self)
    @State private var awaited: Card.ID?
    @State private var anchor: Card.ID?
    @State private var slot: ReorderDifference<Card.ID, ColumnID>.Destination?

    public init(
        _ board: Binding<Board<ColumnID, Card>>, selection: Binding<Set<Card.ID>>? = nil, actions: BoardActions<ColumnID, Card> = .init(), @ContentBuilder card: @escaping (Card) -> CardContent,
        @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer, @ContentBuilder accessory: @escaping (BoardColumn<ColumnID, Card>) -> Accessory
    ) {
        _board = board
        self.selection = selection
        self.actions = actions
        content = card
        self.footer = footer
        self.accessory = accessory
    }

    public init(
        _ board: Binding<Board<ColumnID, Card>>, selection: Binding<Set<Card.ID>>? = nil, actions: BoardActions<ColumnID, Card> = .init(), @ContentBuilder card: @escaping (Card) -> CardContent
    ) where Footer == EmptyView, Accessory == EmptyView { self.init(board, selection: selection, actions: actions, card: card, footer: { _ in EmptyView() }, accessory: { _ in EmptyView() }) }

    // --- [RENDERING]

    public var body: some View {
        let selectAll: (() -> Void)? = selection.map { selection in { selection.commit(Set(cardIDs)) } }
        let place: Focus? = focused.map { card in Focus(card: card, place: board.location(of: card)) }
        ScrollView([.horizontal, .vertical]) { arranged }.offersReload().concentricScrollIndicators(edges: .all).scrollPosition($position).scrollBounceBehavior(
            .basedOnSize, axes: [.horizontal, .vertical]
        ).onCommand(#selector(NSResponder.selectAll(_:)), perform: selectAll).onChange(of: focused) { _, card in awaited = card == awaited ? nil : awaited }.onChange(
            of: selection == nil ? [] : cardIDs
        ) { _, ids in model?.wrappedValue.keep(only: ids) }.onChange(of: place) { previous, current in
            focus(current?.place == nil && previous?.card == current?.card ? previous?.place.flatMap(board.card(nearest:)) : nil)
        }
    }

    private var arranged: some View {
        let dragged: [Card.ID] = selection.map { selection in board.cards(selection.wrappedValue).map(\.id) } ?? []
        return columns.reorderContainer(for: Card.self, in: ColumnID.self, isEnabled: isEnabled) { difference in move(Set(difference.sources), to: difference.destination) }.dropConfiguration {
            session in
            switch admitted(session) {
            case let destination?: DropConfiguration(operation: .move, destination: destination)
            case nil: DropConfiguration(operation: .forbidden)
            }
        }.onDropSessionUpdated { session in $slot.commit(session.phase == .active ? admitted(session) : nil) }.sensoryFeedback(.alignment, trigger: slot) { previous, current in
            previous != nil && current != nil
        }.dragContainerSelection(dragged)
    }

    private var columns: some View {
        LazyHStack(alignment: .top, spacing: theme.spacing.md) { ForEach(board.columns) { column in columnView(column) } }.scrollTargetLayout().padding(theme.spacing.contentPadding).reorders(
            steps: { (card: Card.ID) in board.steps(for: chosen(with: card), from: card, allows: actions.allows) },
            move: { cards, destination in move(Set(cards.flatMap(chosen(with:))), to: destination) }
        ).accessibilityElement(children: .contain)
    }

    private func admitted(_ session: DropSession) -> ReorderDifference<Card.ID, ColumnID>.Destination? {
        let cards = session.localSession?.draggedItemIDs(for: Card.ID.self) ?? []
        return destination(of: session).flatMap { destination in board.canMove(cards, to: destination, allows: actions.allows) ? destination : nil }
    }

    private func destination(of session: DropSession) -> ReorderDifference<Card.ID, ColumnID>.Destination? {
        let leading = layoutDirection == .leftToRight ? session.location.x : session.size.width - session.location.x
        let hovered = board.column(at: leading - theme.spacing.contentPadding, width: theme.board.columnWidth, spacing: theme.spacing.md)
        return hovered.flatMap { column in column.cards.isEmpty ? .init(position: .end, collectionID: column.id) : nil } ?? session.reorderDestination(for: Card.self, in: ColumnID.self)
    }

    private func columnView(_ column: BoardColumn<ColumnID, Card>) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            header(column)
            LazyVStack(alignment: .leading, spacing: theme.spacing.item) {
                ForEach(column.cards) { card in row(card) }.reorderable(collectionID: column.id)
                column.cards.isEmpty ? Text(.noCards).font(theme.typography.callout).foregroundStyle(theme.colors.secondary).frame(maxWidth: .infinity, minHeight: theme.board.emptyColumnHeight) : nil
            }
            footer(column)
        }.padding(theme.spacing.contentPadding).frame(width: theme.board.columnWidth, alignment: .topLeading).surface(.opaque(.raisedSurface), in: theme.surfaceShape(.panel)).accessibilityElement(
            children: .contain)
    }

    private func header(_ column: BoardColumn<ColumnID, Card>) -> some View {
        let count = column.cards.count
        return HStack(spacing: theme.spacing.xs) {
            column.tint.map { tint in Circle().fill(tint).frame(width: theme.board.markDiameter, height: theme.board.markDiameter).accessibilityHidden(true) }
            Text(column.title).textRole(.headline).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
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

    private func row(_ card: Card) -> some View {
        let activates = actions.open != nil || selection != nil
        return content(card).frame(maxWidth: .infinity, alignment: .leading).contentShape([.interaction, .focusEffect], theme.surfaceShape(.control)).selectionCue(
            selection?.wrappedValue.contains(card.id) == true, in: theme.surfaceShape(.control), prominence: .always
        ).onPrimaryClick(of: card.id) { modifiers, count in
            focused = card.id
            activate(card.id, modifiers: modifiers, clicks: count)
        }.focusable(isEnabled).focused($focused, equals: card.id).onFieldKey(RovingDelta.keys) { press in navigate(press, from: card.id) }.onFieldKey([.return], phases: .down) { press in
            press.heldModifiers.isEmpty && open(card.id)
        }.reorderItem(card.id).contextMenu { ReorderButtons(card.id) }.accessibilityAddTraits(activates ? .isButton : []).accessibilityAction { activate(card.id, modifiers: .command) }
            .onDeleteCommand(perform: actions.onDelete.map { onDelete in { onDelete(Set(board.cards(chosen(with: card.id)).map(\.id))) } }).onAppear {
                focused = awaited == card.id ? card.id : focused
            }
    }

    // --- [SELECTION]

    private var cardIDs: [Card.ID] { board.columns.flatMap { column in column.cards.map(\.id) } }
    private var model: Binding<SelectionModel<Card.ID>>? { selection?.model(in: cardIDs, anchor: $anchor, focus: .constant(focused)) }

    private func chosen(with card: Card.ID) -> Set<Card.ID> {
        let selected = selection?.wrappedValue ?? []
        return selected.contains(card) ? selected : [card]
    }

    @discardableResult private func open(_ card: Card.ID) -> Bool {
        let opening = actions.open.flatMap { open in board[card].map { card in { open(card) } } }
        opening?()
        return opening != nil
    }

    private func activate(_ card: Card.ID, modifiers: EventModifiers, clicks: Int = 1) {
        switch (model, clicks) {
        case (let model?, 1): model.wrappedValue.select(card, in: cardIDs, modifiers: modifiers)
        case (nil, 1), (.some, 2): open(card)
        default: ()
        }
    }

    // --- [KEYS]

    private func navigate(_ press: KeyPress, from card: Card.ID) -> Bool {
        let isWalked = press.heldModifiers.isSubset(of: selection == nil ? [] : .shift)
        let delta = isWalked ? RovingDelta.movement(for: press.key, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) : nil
        let walk: (() -> Void)? = delta.flatMap { delta in board.stepping(delta, from: card) }.map { next in
            {
                focus(next)
                model?.wrappedValue.select(next, in: cardIDs, modifiers: press.heldModifiers)
            }
        }
        walk?()
        return walk != nil
    }

    private func focus(_ card: Card.ID?) {
        let column = card.flatMap(board.column(of:))?.id
        $position.commit(column.map { column in ScrollPosition(id: column) } ?? position)
        (focused, awaited) = column == nil ? (focused, awaited) : (card, card)
    }

    // --- [MOVES]

    private func move(_ cards: Set<Card.ID>, to destination: ReorderDifference<Card.ID, ColumnID>.Destination) {
        let affected = Set(cards.compactMap { board.column(of: $0)?.id }).union([destination.collectionID])
        let order = { affected.map { column in board.columns[id: column]?.cards.map(\.id) } }
        let (previous, moved) = (order(), board.cards(cards).map(\.id))
        let place: (() -> Void)? = (isEnabled ? board.moving(cards, to: destination, allows: actions.allows) : nil).map { arranged in
            { withAnimation(theme.motion.animation(.snappy, policy: motionPolicy, fallback: .cut)) { board = arranged } }
        }
        place?()
        let isMoved = order() != previous
        focus(isMoved ? focused : nil)
        (isMoved ? moved.first : nil).flatMap(announcement(ofMoved:))?.post()
        (isMoved ? actions.onMove : nil)?(moved, destination)
    }

    private func announcement(ofMoved card: Card.ID) -> AccessibilityNotification.Announcement? {
        board.location(of: card).map { place in
            let column = board.columns[place.column]
            return AccessibilityNotification.Announcement(
                LocalizedStringResource("Moved to \(column.title.resolved(in: locale)), \(place.row + 1) of \(column.cards.count)", bundle: .module).resolved(in: locale))
        }
    }
}
