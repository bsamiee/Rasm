internal import Accessibility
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
    private let allows: (Card, ColumnID, ColumnID) -> Bool
    private let open: ((Card) -> Void)?
    private let content: (Card) -> CardContent
    private let footer: (BoardColumn<ColumnID, Card>) -> Footer
    private let accessory: (BoardColumn<ColumnID, Card>) -> Accessory

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Card.ID?
    @State private var position = ScrollPosition(idType: ColumnID.self)

    public init(
        _ board: Binding<Board<ColumnID, Card>>, allows: @escaping (_ card: Card, _ from: ColumnID, _ to: ColumnID) -> Bool = { _, _, _ in true }, open: ((Card) -> Void)? = nil,
        @ContentBuilder card: @escaping (Card) -> CardContent, @ContentBuilder footer: @escaping (BoardColumn<ColumnID, Card>) -> Footer,
        @ContentBuilder accessory: @escaping (BoardColumn<ColumnID, Card>) -> Accessory
    ) {
        _board = board
        self.allows = allows
        self.open = open
        content = card
        self.footer = footer
        self.accessory = accessory
    }

    public init(
        _ board: Binding<Board<ColumnID, Card>>, allows: @escaping (_ card: Card, _ from: ColumnID, _ to: ColumnID) -> Bool = { _, _, _ in true }, open: ((Card) -> Void)? = nil,
        @ContentBuilder card: @escaping (Card) -> CardContent
    ) where Footer == EmptyView, Accessory == EmptyView { self.init(board, allows: allows, open: open, card: card, footer: { _ in EmptyView() }, accessory: { _ in EmptyView() }) }

    public var body: some View {
        ScrollView([.horizontal, .vertical]) {
            LazyHStack(alignment: .top, spacing: theme.spacing.md) { ForEach(board.columns) { column in columnView(column) } }.scrollTargetLayout().padding(theme.spacing.contentPadding)
                .reorderContainer(for: Card.self, in: ColumnID.self, isEnabled: isEnabled) { difference in move(difference.sources, to: difference.destination) }.dropConfiguration { session in
                    let cards = session.localSession?.draggedItemIDs(for: Card.ID.self) ?? []
                    let isAccepted = session.reorderDestination(for: Card.self, in: ColumnID.self).map { board.canMove(cards, to: $0, allows: allows) } == true
                    return DropConfiguration(operation: isAccepted ? .move : .forbidden)
                }
        }.concentricScrollIndicators(edges: .all).scrollPosition($position).scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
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
            Text(column.title).font(theme.typography.headline).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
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
        let steps = { board.steps(for: card.id, allows: allows) }
        let land = { (destination: ReorderDifference<Card.ID, ColumnID>.Destination) in move([card.id], to: destination) }
        return content(card).frame(maxWidth: .infinity, alignment: .leading).contentShape([.interaction, .focusEffect], theme.surfaceShape(.control)).onTapGesture {
            focused = card.id
            open?(card)
        }.focusable(isEnabled).focused($focused, equals: card.id).onKeyPress(keys: RovingDelta.keys.union([.return]), phases: [.down, .repeat]) { press in navigate(press, from: card) }.reorderActions(
            steps, move: land
        ).contextMenu { ReorderActions(steps, move: land) }.accessibilityAddTraits(open == nil ? [] : .isButton).accessibilityAction { open?(card) }
    }

    private func navigate(_ press: KeyPress, from card: Card) -> KeyPress.Result {
        let delta = press.heldModifiers.isEmpty ? RovingDelta.movement(for: press.key, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) : nil
        switch (delta.flatMap { board.stepping($0, from: card.id) }, press.heldModifiers.isEmpty && press.key == .return ? open : nil) {
        case (let next?, _):
            focus(next)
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
            focused = card
        case nil: ()
        }
    }

    private func move(_ ids: [Card.ID], to destination: ReorderDifference<Card.ID, ColumnID>.Destination) {
        switch isEnabled ? board.moving(ids, to: destination, allows: allows) : nil {
        case let moved?:
            withAnimation(theme.motion.animation(.snappy, policy: motionPolicy)) { board = moved }
            focus(focused)
            announce(ids.first)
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
