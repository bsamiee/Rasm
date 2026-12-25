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

public struct BoardView<ColumnID: Hashable & Sendable, Card: Identifiable, CardContent: View, Footer: View, Accessory: View>: View where Card.ID: Sendable {
    @Binding private var board: Board<ColumnID, Card>
    private let selection: Binding<Set<Card.ID>>?
    private let allows: (Card, ColumnID, ColumnID) -> Bool
    private let open: ((Card) -> Void)?
    private let onMove: (([Card.ID], ReorderDifference<Card.ID, ColumnID>.Destination) -> Void)?
    private let onDelete: ((Set<Card.ID>) -> Void)?
    private let content: (Card) -> CardContent
    private let footer: (BoardColumn<ColumnID, Card>) -> Footer
    private let accessory: (BoardColumn<ColumnID, Card>) -> Accessory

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
        _ board: Binding<Board<ColumnID, Card>>, selection: Binding<Set<Card.ID>>? = nil, allows: @escaping (_ card: Card, _ from: ColumnID, _ to: ColumnID) -> Bool = { _, _, _ in true },
        open: ((Card) -> Void)? = nil, onMove: (([Card.ID], ReorderDifference<Card.ID, ColumnID>.Destination) -> Void)? = nil, onDelete: ((Set<Card.ID>) -> Void)? = nil,
        @ContentBuilder card: @escaping (Card) -> CardContent, @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer,
        @ContentBuilder accessory: @escaping (BoardColumn<ColumnID, Card>) -> Accessory
    ) {
        _board = board
        self.selection = selection
        self.allows = allows
        self.open = open
        self.onMove = onMove
        self.onDelete = onDelete
        content = card
        self.footer = footer
        self.accessory = accessory
    }

    public init(
        _ board: Binding<Board<ColumnID, Card>>, selection: Binding<Set<Card.ID>>? = nil, allows: @escaping (_ card: Card, _ from: ColumnID, _ to: ColumnID) -> Bool = { _, _, _ in true },
        open: ((Card) -> Void)? = nil, onMove: (([Card.ID], ReorderDifference<Card.ID, ColumnID>.Destination) -> Void)? = nil, onDelete: ((Set<Card.ID>) -> Void)? = nil,
        @ContentBuilder card: @escaping (Card) -> CardContent
    ) where Footer == EmptyView, Accessory == EmptyView {
        self.init(board, selection: selection, allows: allows, open: open, onMove: onMove, onDelete: onDelete, card: card, footer: { _ in EmptyView() }, accessory: { _ in EmptyView() })
    }

    public var body: some View {
        ScrollView([.horizontal, .vertical]) {
            LazyHStack(alignment: .top, spacing: theme.spacing.md) { ForEach(board.columns) { column in columnView(column) } }.scrollTargetLayout().padding(theme.spacing.contentPadding).reorders(
                steps: { (card: Card.ID) in board.steps(for: card, allows: allows) },
                move: { cards, destination in
                    let together = cards.reduce(into: Set<Card.ID>()) { together, card in together.formUnion(chosen(with: card)) }
                    let ordered = board.cards(together).map(\.id)
                    move(board.canMove(ordered, to: destination, allows: allows) ? ordered : cards, destination)
                }
            ).accessibilityElement(children: .contain).reorderContainer(for: Card.self, in: ColumnID.self, isEnabled: isEnabled) { difference in move(difference.sources, difference.destination) }
                .dropConfiguration { session in
                    let cards = session.localSession?.draggedItemIDs(for: Card.ID.self) ?? []
                    return destination(of: session).map { destination in
                        DropConfiguration(operation: board.canMove(cards, to: destination, allows: allows) ? .move : .forbidden, destination: destination)
                    } ?? DropConfiguration(operation: .forbidden)
                }.onDropSessionUpdated { session in $slot.commit(session.phase == .active ? destination(of: session) : nil) }.sensoryFeedback(.alignment, trigger: slot) { previous, current in
                    previous != nil && current != nil
                }.dragContainerSelection(Array(selection?.wrappedValue ?? []))
        }.offersReload().concentricScrollIndicators(edges: .all).scrollPosition($position).scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical]).onChange(of: focused) { _, card in
            awaited = card == awaited ? nil : awaited
        }.onCommand(#selector(NSResponder.selectAll(_:)), perform: selection.map { selection in { selection.wrappedValue = Set(cardIDs) } }).onChange(of: selection == nil ? [] : cardIDs) { _, ids in
            change { $0.keep(only: ids) }
        }.onChange(of: focused.map { card in board.location(of: card) }) { previous, current in
            switch (previous, current) {
            case (let place??, .some(nil)): focus(board.card(nearest: place))
            case (_, _): ()
            }
        }
    }

    private func destination(of session: DropSession) -> ReorderDifference<Card.ID, ColumnID>.Destination? {
        let leading = layoutDirection == .leftToRight ? session.location.x : session.size.width - session.location.x
        let hovered = board.column(at: leading - theme.spacing.contentPadding, width: theme.board.columnWidth, spacing: theme.spacing.md)
        return switch hovered {
        case let column? where column.cards.isEmpty: .init(position: .end, collectionID: column.id)
        case .some, nil: session.reorderDestination(for: Card.self, in: ColumnID.self)
        }
    }

    private func columnView(_ column: BoardColumn<ColumnID, Card>) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            header(column)
            LazyVStack(alignment: .leading, spacing: theme.spacing.item) {
                ForEach(column.cards) { card in row(card) }.reorderable(collectionID: column.id)
                column.cards.isEmpty
                    ? Text("No cards", bundle: .module).font(theme.typography.callout).foregroundStyle(theme.colors.secondary).frame(maxWidth: .infinity, minHeight: theme.board.emptyColumnHeight)
                    : nil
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
        content(card).frame(maxWidth: .infinity, alignment: .leading).contentShape([.interaction, .focusEffect], theme.surfaceShape(.control)).selectionCue(
            selection?.wrappedValue.contains(card.id) == true, in: theme.surfaceShape(.control), prominence: .always
        ).onTapGesture { click(card) }.simultaneousGesture(TapGesture(count: 2).onEnded { (selection == nil ? nil : open)?(card) }).focusable(isEnabled).focused($focused, equals: card.id).onKeyPress(
            keys: RovingDelta.keys.union([.return]), phases: [.down, .repeat]
        ) { press in navigate(press, from: card) }.reorderItem(card.id).contextMenu { ReorderButtons(card.id) }.accessibilityAddTraits(open == nil && selection == nil ? [] : .isButton)
            .accessibilityAction { activate(card) }.onDeleteCommand(perform: onDelete.map { onDelete in { onDelete(chosen(with: card.id)) } }).onAppear {
                focused = awaited == card.id ? card.id : focused
            }
    }

    // --- [SELECTION]

    private var cardIDs: [Card.ID] { board.columns.flatMap { column in column.cards.map(\.id) } }

    private func chosen(with card: Card.ID) -> Set<Card.ID> { selection.map(\.wrappedValue).flatMap { $0.contains(card) ? $0 : nil } ?? [card] }

    private func change(_ edit: (inout SelectionModel<Card.ID>) -> Void) {
        switch selection {
        case let selection?:
            var model = SelectionModel(selection.wrappedValue, anchor: anchor, focus: focused)
            edit(&model)
            anchor = model.anchor
            selection.commit(model.ids)
        case nil: ()
        }
    }

    private func click(_ card: Card) {
        focused = card.id
        switch selection {
        case .some: change { $0.select(card.id, in: cardIDs, modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags)) }
        case nil: open?(card)
        }
    }

    private func activate(_ card: Card) {
        switch selection {
        case .some: change { $0.select(card.id, in: cardIDs, modifiers: .command) }
        case nil: open?(card)
        }
    }

    // --- [KEYS]

    private func navigate(_ press: KeyPress, from card: Card) -> KeyPress.Result {
        let isWalked = press.heldModifiers.isSubset(of: selection == nil ? [] : .shift)
        let delta = isWalked ? RovingDelta.movement(for: press.key, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) : nil
        switch (delta.flatMap { board.stepping($0, from: card.id) }, press.heldModifiers.isEmpty && press.key == .return ? open : nil) {
        case (let next?, _):
            focus(next)
            change { $0.select(next, in: cardIDs, modifiers: press.heldModifiers) }
            return .handled
        case (nil, let open?):
            open(card)
            return .handled
        case (nil, nil): return .ignored
        }
    }

    private func focus(_ card: Card.ID?) {
        switch card.flatMap(board.location(of:)) {
        case let place?:
            position.scrollTo(id: board.columns[place.column].id)
            (focused, awaited) = (card, card)
        case nil: ()
        }
    }

    private func move(_ ids: [Card.ID], _ destination: ReorderDifference<Card.ID, ColumnID>.Destination) {
        switch isEnabled ? board.moving(ids, to: destination, allows: allows) : nil {
        case let moved?:
            withAnimation(theme.motion.animation(.snappy, policy: motionPolicy)) { board = moved }
            focus(focused)
            announce(ids.first)
            onMove?(ids, destination)
        case nil: ()
        }
    }

    private func announce(_ card: Card.ID?) {
        switch card.flatMap(board.location(of:)) {
        case let place?:
            let column = board.columns[place.column]
            AccessibilityNotification.Announcement(String(localized: "Moved to \(String(localized: column.title)), \(place.row + 1) of \(column.cards.count)", bundle: .module)).post()
        case nil: ()
        }
    }
}
