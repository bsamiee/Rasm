internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum FittedWidth: Layout {
    case limited(CGFloat)
    case balanced(precision: CGFloat)

    struct Measurement {
        let room: ProposedViewSize
        let proposal: ProposedViewSize
    }

    func makeCache(subviews _: Subviews) -> Measurement? { nil }

    func sizeThatFits(proposal room: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGSize {
        let proposal = proposal(in: room, subviews, cache: &cache)
        return subviews.first?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal room: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: proposal(in: room, subviews, cache: &cache))
    }

    private func fitted(_ content: LayoutSubview, in room: ProposedViewSize) -> ProposedViewSize {
        let ideal = content.sizeThatFits(.unspecified)
        switch self {
        case .limited(let limit): return ProposedViewSize(width: min(ideal.width, room.width ?? limit, limit), height: room.height)
        case .balanced(let precision):
            let wrapped = content.sizeThatFits(ProposedViewSize(width: room.width, height: nil))
            let height = { (width: CGFloat) in content.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
            let lines = ideal.height.positiveFinite.map { line in (wrapped.height / line).rounded() } ?? 1
            let steps: Range<Int> =
                switch (Int(exactly: (ideal.width / lines / precision).rounded(.down)), Int(exactly: (wrapped.width / precision).rounded(.up))) {
                case (let lower?, let upper?) where lines > 1 && lines.isFinite && lower < upper: lower..<upper
                default: 0..<0
                }
            let narrowest = min(wrapped.width, CGFloat(steps.partitioningIndex { step in height(CGFloat(step) * precision) <= wrapped.height }) * precision)
            return ProposedViewSize(width: !steps.isEmpty && height(narrowest) <= wrapped.height ? narrowest : room.width, height: nil)
        }
    }

    private func proposal(in room: ProposedViewSize, _ subviews: Subviews, cache: inout Measurement?) -> ProposedViewSize {
        let proposal = cache.flatMap { measured in measured.room == room ? measured.proposal : nil } ?? subviews.first.map { content in fitted(content, in: room) } ?? room
        cache = Measurement(room: room, proposal: proposal)
        return proposal
    }
}

private struct IdealWidthProbe: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize { subviews.first?.sizeThatFits(proposal) ?? .zero }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let ideal = CGSize(width: subviews.first?.sizeThatFits(.unspecified).width ?? 0, height: 0)
        zip(subviews, [bounds.size, ideal]).forEach { subview, size in subview.place(at: bounds.origin, proposal: ProposedViewSize(size)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func fittedWidth(maxWidth limit: CGFloat = .infinity) -> some View {
        let layout = FittedWidth.limited(limit.isNaN ? .infinity : max(0, limit))
        return layout { self }
    }

    public func balancedLines(precision: CGFloat = 1) -> some View {
        let layout = FittedWidth.balanced(precision: precision.positiveFinite ?? 1)
        return layout { self }
    }

    func reportsIdealWidth(@ContentBuilder to report: @escaping (CGFloat) -> some View) -> some View {
        IdealWidthProbe {
            self
            GeometryReader { proxy in report(proxy.size.width) }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
