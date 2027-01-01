public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PaddingInsets: Hashable, Sendable {
    public static let zero = Self()

    public var top: Double = 0
    public var bottom: Double = 0
    public var left: Double = 0
    public var right: Double = 0

    public static func uniform(_ inset: Double) -> Self { Self(top: inset, bottom: inset, left: inset, right: inset) }

    public func insetting(_ rect: CGRect, minimumSize: CGSize = .zero) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY + top, width: max(minimumSize.width, rect.width - left - right), height: max(minimumSize.height, rect.height - top - bottom))
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct PaddingPolicy: Hashable, Sendable {
    public var outer: PaddingInsets = .zero
    public var externalBar: Double = 0
    public var windowGap: Double = 0
    public var ignoreNotch: Bool = false
    public var minimumDiagonalInches: Double = 0
    public var stageManagerStrip: Double = 190
    public var stageManagerGap: Double = 8
    public var skipInnerGapForCentering: Bool = true
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    public func paddedBounds(using policy: PaddingPolicy = PaddingPolicy()) -> CGRect {
        let bounds = configuration.bounds
        let top = policy.ignoreNotch ? visibleBounds.minY : usableBounds.minY
        let base = top < usableBounds.minY ? CGRect(x: usableBounds.minX, y: top, width: usableBounds.width, height: usableBounds.maxY - top) : usableBounds
        let strip = { (edge: Direction, margin: Double) -> Double in
            let measured = stageManagerExtent.map { extent in max(0, extent + policy.stageManagerGap - margin) }
            return edge == stageManagerEdge ? measured ?? policy.stageManagerStrip : 0
        }
        let (left, right) = (strip(.left, base.minX - bounds.minX), strip(.right, bounds.maxX - base.maxX))
        return configuration.diagonalInches >= policy.minimumDiagonalInches
            ? PaddingInsets(top: policy.outer.top + policy.externalBar, bottom: policy.outer.bottom, left: policy.outer.left + left, right: policy.outer.right + right).insetting(base) : base
    }

    public func measuring(stageManagerWindows windows: some Sequence<CGRect>, minimumThumbnail: Double = 16, maximumFraction: Double = 0.25, last: Double? = nil) -> Self {
        let bounds = configuration.bounds
        var measured = self
        measured.stageManagerExtent = stageManagerEdge.flatMap { edge in
            let limit = bounds.facing(edge)
            let maximum = limit.width * min(max(0, maximumFraction), 1)
            let extents = windows.lazy.filter { window in window.isFiniteNonEmpty && bounds.contains(window) && min(window.width, window.height) >= minimumThumbnail }.compactMap { window -> Double? in
                let strip = window.facing(edge)
                let extent = limit.maxX - strip.minX
                return limit.maxX - strip.maxX < strip.width && extent <= maximum ? extent : nil
            }
            return extents.max() ?? last
        }
        return measured
    }
}
