internal import Desktop
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct ProportionalFrame: LayoutValueKey { static let defaultValue = CGRect(x: 0, y: 0, width: 1, height: 1) }

@MemberwiseInit(.public) public struct ProportionalFrameLayout: Layout {
    public var referenceSize: CGSize
    public var minimumSize: CGSize = .zero

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let size = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let proposed = proposal.replacingUnspecifiedDimensions(by: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
        let fit = min(proposed.width / size.width, proposed.height / size.height)
        let scale = fit.isFinite ? max(0, fit) : idealScale(for: subviews, within: CGRect(origin: .zero, size: size))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    public func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.forEach { subview in
            let frame = subview[ProportionalFrame.self].denormalized(in: bounds)
            let shown = bounds.intersection(frame)
            let target = (shown.isNull ? CGRect(x: frame.midX, y: frame.midY, width: 0, height: 0) : shown).clamped(to: bounds, minSize: minimumSize)
            subview.place(at: CGPoint(x: target.midX, y: target.midY), anchor: .center, proposal: ProposedViewSize(target.size))
        }
    }

    private func idealScale(for subviews: Subviews, within reference: CGRect) -> CGFloat {
        let least = max(minimumSize.width / reference.width, minimumSize.height / reference.height)
        let ideal = subviews.reduce(least) { scale, subview in
            let ideal = subview.sizeThatFits(.unspecified)
            let shown = reference.intersection(subview[ProportionalFrame.self].denormalized(in: reference))
            let size = shown.isFiniteNonEmpty ? shown.size : reference.size
            return max(scale, ideal.width / size.width, ideal.height / size.height)
        }
        return min(max(1, least), ideal)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func proportionalFrame(_ frame: CGRect) -> some View { layoutValue(key: ProportionalFrame.self, value: frame) } }
