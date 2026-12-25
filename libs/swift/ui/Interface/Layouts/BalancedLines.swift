public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct BalancedLines: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize { subviews.first.map { text in balanced(text, in: proposal.width) } ?? .zero }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) { subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }

    private func balanced(_ text: LayoutSubview, in width: CGFloat?) -> CGSize {
        let measured = { (width: CGFloat?) in text.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
        let (wrapped, line) = (measured(width), measured(nil))
        let lines = (wrapped.height / max(1, line.height)).rounded()
        let start = (low: (line.width / max(1, lines)).rounded(.down), high: wrapped.width)
        let steps = sequence(first: start) { range in
            let middle = ((range.low + range.high) / 2).rounded()
            let isNarrowest = range.high - range.low <= 1
            let halved = measured(middle).height <= wrapped.height + 0.5 ? (low: range.low, high: middle) : (low: middle, high: range.high)
            return isNarrowest ? nil : halved
        }
        let narrowest = steps.reduce(wrapped.width) { _, range in range.high }
        return lines <= 1 ? wrapped : CGSize(width: narrowest, height: wrapped.height)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func balancedLines() -> some View { BalancedLines { self } } }
