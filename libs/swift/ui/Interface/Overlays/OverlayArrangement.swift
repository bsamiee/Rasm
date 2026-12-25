internal import ConcurrencyExtras
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    public struct Arrangement: Hashable, Sendable {
        private enum Form: Hashable {
            case column(spacing: CGFloat?)
            case row(spacing: CGFloat?)
            case pile
        }

        public var newestAtEdge: Bool
        public var deck: Deck?

        private let axis: Axis?
        private let identity: ConcurrencyExtras.AnyHashableSendable
        private let make: @Sendable (UnitPoint) -> AnyLayout

        private init(_ identity: some Hashable & Sendable, along axis: Axis?, newestAtEdge: Bool, deck: Deck?, make: @escaping @Sendable (UnitPoint) -> AnyLayout) {
            (self.newestAtEdge, self.deck, self.axis, self.identity, self.make) = (newestAtEdge, deck, axis, ConcurrencyExtras.AnyHashableSendable(identity), make)
        }

        public init(_ layout: some Layout & Hashable & Sendable, along axis: Axis? = nil, newestAtEdge: Bool = true, deck: Deck? = nil) {
            self.init(layout, along: axis, newestAtEdge: newestAtEdge, deck: deck) { _ in AnyLayout(layout) }
        }

        public static func column(spacing: CGFloat? = nil, newestAtEdge: Bool = true, deck: Deck? = nil) -> Self {
            Self(Form.column(spacing: spacing), along: .vertical, newestAtEdge: newestAtEdge, deck: deck) { AnyLayout(VStackLayout(alignment: $0.alignment.horizontal, spacing: spacing)) }
        }

        public static func row(spacing: CGFloat? = nil, newestAtEdge: Bool = true, deck: Deck? = nil) -> Self {
            Self(Form.row(spacing: spacing), along: .horizontal, newestAtEdge: newestAtEdge, deck: deck) { AnyLayout(HStackLayout(alignment: $0.alignment.vertical, spacing: spacing)) }
        }

        public static func pile(deck: Deck? = nil) -> Self { Self(Form.pile, along: nil, newestAtEdge: false, deck: deck) { AnyLayout(ZStackLayout(alignment: $0.alignment)) } }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity && (lhs.axis, lhs.newestAtEdge, lhs.deck) == (rhs.axis, rhs.newestAtEdge, rhs.deck) }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(identity)
            hasher.combine(newestAtEdge)
            hasher.combine(deck)
        }

        func layout(at placement: UnitPoint, isFolded: Bool) -> AnyLayout {
            switch (isFolded, deck) {
            case (true, let deck?): AnyLayout(DeckLayout(deck: deck, placement: placement))
            case (true, nil), (false, _): make(placement)
            }
        }

        func placesNewestFirst(at placement: UnitPoint) -> Bool {
            switch axis {
            case .vertical?: newestAtEdge && placement.y < 0.5
            case .horizontal?: newestAtEdge && placement.x < 0.5
            case nil: false
            }
        }
    }

    @MemberwiseInit(.public) public struct Deck: Hashable, Sendable {
        public var peek: CGFloat = 10
        public var scale: CGFloat = 0.05
        public var visible: Int = 3
        public var foldDelay: Duration = .milliseconds(220)

        func step(at depth: Int) -> CGFloat { CGFloat(min(depth, max(0, visible - 1))) }

        func shows(_ depth: Int) -> Bool { depth < max(1, visible) }

        func scale(at depth: Int) -> CGFloat { max(0, 1 - scale * step(at: depth)) }

        func arranged(_ sizes: [CGSize], at placement: UnitPoint) -> (size: CGSize, frames: [CGRect]) {
            let front = sizes.first?.height ?? 0
            let reaches = sizes.enumerated().map { depth, size in max(size.height, front + peek * step(at: depth)) }
            let whole = CGSize(width: sizes.lazy.map(\.width).max() ?? 0, height: reaches.max() ?? 0)
            let frames = zip(sizes, reaches).map { size, reach in
                CGRect(x: (whole.width - size.width) * placement.x, y: placement.y < 0.5 ? reach - size.height : whole.height - reach, width: size.width, height: size.height)
            }
            return (whole, frames)
        }
    }
}

struct OverlayDepth: LayoutValueKey { static let defaultValue = 0 }

private struct DeckLayout: Layout {
    let deck: Overlay.Deck
    let placement: UnitPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize { arranged(subviews, in: proposal).size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let (_, cards, frames) = arranged(subviews, in: proposal)
        zip(cards, frames).forEach { card, frame in card.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size)) }
    }

    private func arranged(_ subviews: Subviews, in proposal: ProposedViewSize) -> (size: CGSize, cards: [LayoutSubview], frames: [CGRect]) {
        let cards = subviews.sorted { first, second in first[OverlayDepth.self] < second[OverlayDepth.self] }
        let (size, frames) = deck.arranged(cards.map { card in card.sizeThatFits(proposal) }, at: placement)
        return (size, cards, frames)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UnitPoint { var alignment: Alignment { Alignment(horizontal: x < 0.5 ? .leading : x > 0.5 ? .trailing : .center, vertical: y < 0.5 ? .top : y > 0.5 ? .bottom : .center) } }
