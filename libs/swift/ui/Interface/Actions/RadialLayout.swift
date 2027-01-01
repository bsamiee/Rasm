public import CoreGraphics
private import Darwin
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RadialLayout: Layout, Equatable {
    enum Slot: LayoutValueKey { static let defaultValue: (index: Int, count: Int)? = nil }

    public var radius: CGFloat
    public var metrics: RadialMetrics = .standard
    public var angle: Angle = .zero
    public var spacing: Angle? = nil

    private var distance: CGFloat { radius.nonnegativeFinite ?? 0 }

    public func offset(at index: Int, count: Int, layoutDirection: LayoutDirection = .leftToRight) -> CGSize {
        let slots = 0..<max(0, count)
        let turn: Angle =
            switch spacing {
            case nil: .degrees(metrics.sector(at: index, count: slots.count).angle)
            case let step?: step * (Double(index) - Double(slots.count - 1) / 2)
            }
        let radians = (angle + turn).radians
        let horizontal = layoutDirection == .rightToLeft ? -distance : distance
        return slots.contains(index) && radians.isFinite ? CGSize(width: sin(radians) * horizontal, height: -cos(radians) * distance) : .zero
    }

    public func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let diameter = 2 * distance
        let largest = subviews.reduce(CGSize.zero) { largest, view in
            let size = view.sizeThatFits(.unspecified)
            return CGSize(width: max(largest.width, size.width), height: max(largest.height, size.height))
        }
        return CGSize(width: diameter + largest.width, height: diameter + largest.height)
    }

    public func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.enumerated().forEach { index, view in
            let slot = view[Slot.self] ?? (index: index, count: subviews.count)
            let shift = offset(at: slot.index, count: slot.count)
            view.place(at: CGPoint(x: bounds.midX + shift.width, y: bounds.midY + shift.height), anchor: .center, proposal: .unspecified)
        }
    }
}
