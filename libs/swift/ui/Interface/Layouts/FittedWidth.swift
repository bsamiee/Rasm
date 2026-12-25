public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct FittedWidth: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        subviews.first.map { content in
            let width = min(content.sizeThatFits(.unspecified).width, proposal.width ?? limit, limit)
            return content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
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
    public func fittedWidth(maxWidth limit: CGFloat = .infinity) -> some View { FittedWidth(limit: limit.isNaN ? .infinity : max(0, limit)) { self } }

    public func helpWhenTruncated(_ text: Text) -> some View { modifier(TruncationHelp(text: text)) }
}
