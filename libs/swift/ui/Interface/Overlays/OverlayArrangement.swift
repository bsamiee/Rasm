internal import ConcurrencyExtras
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    public struct Arrangement: Hashable, Sendable {
        public var newestAtEdge: Bool
        public var collapsedStack: CollapsedStack?

        private let axis: Axis?
        private let identity: ConcurrencyExtras.AnyHashableSendable
        private let make: @Sendable (UnitPoint) -> AnyLayout

        public init(_ layout: some Layout & Hashable & Sendable, along axis: Axis? = nil, newestAtEdge: Bool = true, collapsedStack: CollapsedStack? = nil) {
            self.init(layout, along: axis, newestAtEdge: newestAtEdge, collapsedStack: collapsedStack) { _ in AnyLayout(layout) }
        }

        private init(_ identity: some Hashable & Sendable, along axis: Axis?, newestAtEdge: Bool, collapsedStack: CollapsedStack?, make: @escaping @Sendable (UnitPoint) -> AnyLayout) {
            (self.newestAtEdge, self.collapsedStack, self.axis, self.identity, self.make) = (newestAtEdge, collapsedStack, axis, ConcurrencyExtras.AnyHashableSendable(identity), make)
        }

        public static func column(spacing: CGFloat? = nil, newestAtEdge: Bool = true, collapsedStack: CollapsedStack? = nil) -> Self {
            Self(spacing, along: .vertical, newestAtEdge: newestAtEdge, collapsedStack: collapsedStack) { AnyLayout(VStackLayout(alignment: $0.alignment.horizontal, spacing: spacing)) }
        }

        public static func row(spacing: CGFloat? = nil, newestAtEdge: Bool = true, collapsedStack: CollapsedStack? = nil) -> Self {
            Self(spacing, along: .horizontal, newestAtEdge: newestAtEdge, collapsedStack: collapsedStack) { AnyLayout(HStackLayout(alignment: $0.alignment.vertical, spacing: spacing)) }
        }

        public static func pile(collapsedStack: CollapsedStack? = nil) -> Self {
            Self(CGFloat?.none, along: nil, newestAtEdge: false, collapsedStack: collapsedStack) { AnyLayout(ZStackLayout(alignment: $0.alignment)) }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity && (lhs.axis, lhs.newestAtEdge, lhs.collapsedStack) == (rhs.axis, rhs.newestAtEdge, rhs.collapsedStack) }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(identity)
            hasher.combine(axis)
            hasher.combine(newestAtEdge)
            hasher.combine(collapsedStack)
        }

        func layout(at placement: UnitPoint, isFolded: Bool) -> AnyLayout {
            switch (isFolded, collapsedStack) {
            case (true, let collapsedStack?): AnyLayout(CollapsedStackLayout(collapsedStack: collapsedStack, placement: placement, axis: axis ?? .vertical))
            case (true, nil), (false, _): make(placement)
            }
        }

        func foldAnchor(at placement: UnitPoint) -> UnitPoint {
            let axis = axis ?? .vertical
            let (start, _) = axis.oriented(Edge.leading, .top)
            return (placement.projected(along: axis).beforeCenter ? start.opposite : start).unitPoint
        }

        func placesNewestFirst(at placement: UnitPoint) -> Bool { newestAtEdge && axis.map { placement.projected(along: $0).beforeCenter } == true }
    }

    @MemberwiseInit(.public) public struct CollapsedStack: Hashable, Sendable {
        public var peek: CGFloat = 10
        public var scale: CGFloat = 0.05
        public var visible: Int = 3
        public var foldDelay: Duration = .milliseconds(220)
        public var foldTiming: Motion.Timing = .snappy

        func step(at depth: Int) -> CGFloat { CGFloat(min(depth, max(1, visible) - 1)) }
        func shows(_ depth: Int) -> Bool { depth < max(1, visible) }
        func scale(at depth: Int) -> CGFloat { max(0, 1 - scale * step(at: depth)) }

        func arranged(_ sizes: [CGSize], at placement: UnitPoint, along axis: Axis = .vertical) -> (size: CGSize, frames: [CGRect]) {
            let (beforeCenter, alignment) = placement.projected(along: axis)
            func dimensions(_ size: CGSize) -> (length: CGFloat, breadth: CGFloat) { axis.oriented(size.width, size.height) }
            let front = dimensions(sizes.first ?? .zero).length
            let gap = peek.nonnegativeFinite ?? 0
            func reach(_ depth: Int) -> CGFloat { front + gap * step(at: depth) }
            let largest = sizes.reduce(CGSize.zero) { held, next in CGSize(width: max(held.width, next.width), height: max(held.height, next.height)) }
            let (longest, cross) = dimensions(largest)
            let span = max(longest, reach(max(0, sizes.count - 1)))
            let (width, height) = axis.oriented(span, cross)
            let frames = sizes.enumerated().map { depth, size in
                let (length, breadth) = dimensions(size)
                let end = max(length, reach(depth))
                let start = beforeCenter ? end - length : span - end
                let (x, y) = axis.oriented(start, (cross - breadth) * alignment)
                return CGRect(origin: CGPoint(x: x, y: y), size: size)
            }
            return (CGSize(width: width, height: height), frames)
        }
    }
}

private struct CollapsedStackLayout: Layout, Equatable {
    struct Measurement {
        let layout: CollapsedStackLayout
        let proposal: ProposedViewSize
        let frames: [CGRect]
    }

    let collapsedStack: Overlay.CollapsedStack
    let placement: UnitPoint
    let axis: Axis

    func makeCache(subviews _: Subviews) -> Measurement? { nil }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGSize {
        let arranged = collapsedStack.arranged(subviews.map { $0.sizeThatFits(proposal) }, at: placement, along: axis)
        cache = Measurement(layout: self, proposal: proposal, frames: arranged.frames)
        return arranged.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) {
        let held = cache.flatMap { $0.layout == self && $0.proposal == proposal && $0.frames.count == subviews.count ? $0.frames : nil }
        let frames = held ?? collapsedStack.arranged(subviews.map { $0.sizeThatFits(proposal) }, at: placement, along: axis).frames
        zip(subviews, frames).forEach { card, frame in card.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UnitPoint {
    fileprivate func projected(along axis: Axis) -> (beforeCenter: Bool, across: CGFloat) {
        let (along, across) = axis.oriented(x, y)
        return (along < Self.center.x, across)
    }

    var alignment: Alignment {
        func guide<Value>(_ offset: CGFloat, _ start: Value, _ center: Value, _ end: Value) -> Value { offset < 0 ? start : offset > 0 ? end : center }
        return Alignment(horizontal: guide(x - Self.center.x, .leading, .center, .trailing), vertical: guide(y - Self.center.y, .top, .center, .bottom))
    }
}
