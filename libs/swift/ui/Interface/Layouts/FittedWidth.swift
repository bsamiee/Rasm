internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum FittedWidth: Layout {
    case limited(CGFloat)
    case balanced(precision: CGFloat)

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        subviews.first.map { content in
            let ideal = content.sizeThatFits(.unspecified)
            switch self {
            case .limited(let limit):
                let width = min(ideal.width, proposal.width ?? limit, limit)
                return content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
            case .balanced(let precision):
                let wrapped = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
                let lines = (wrapped.height / ideal.height).rounded()
                let minimum = (ideal.width / lines / precision).rounded(.down)
                switch (Int(exactly: minimum), Int(exactly: (wrapped.width / precision).rounded(.up))) {
                case (let lower?, let upper?) where lines > 1 && lower < upper:
                    let width = (lower..<upper).partitioningIndex { width in content.sizeThatFits(ProposedViewSize(width: CGFloat(width) * precision, height: nil)).height <= wrapped.height }
                    return CGSize(width: min(wrapped.width, CGFloat(width) * precision), height: wrapped.height)
                default: return wrapped
                }
            }
        } ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

private struct TruncationHelp: ViewModifier {
    let text: Text
    @State private var isCut = false

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            let isTruncated = layouts.contains { $0.layout.isTruncated }
            Color.clear.allowsHitTesting(false).accessibilityHidden(true).onChange(of: isTruncated, initial: true) { _, isTruncated in isCut = isTruncated }
        }.help(isCut ? text : Text(verbatim: ""))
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

    public func helpWhenTruncated(_ text: Text) -> some View { modifier(TruncationHelp(text: text)) }
}
