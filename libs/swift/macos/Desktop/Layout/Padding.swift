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

    func insetting(_ rect: CGRect, minimumSize: CGSize = .zero) -> CGRect {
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
        let base = policy.ignoreNotch ? configuration.bounds : usableBounds
        let bounds = configuration.bounds
        let strip = { (edge: Direction, margin: Double) -> Double in
            let measured = stageManagerExtent.map { extent in max(0, extent + policy.stageManagerGap - margin) }
            return edge == stageManagerEdge ? measured ?? policy.stageManagerStrip : 0
        }
        let (left, right) = (strip(.left, base.minX - bounds.minX), strip(.right, bounds.maxX - base.maxX))
        return configuration.diagonalInches >= policy.minimumDiagonalInches
            ? PaddingInsets(top: policy.outer.top + policy.externalBar, bottom: policy.outer.bottom, left: policy.outer.left + left, right: policy.outer.right + right).insetting(base) : base
    }

    package func measuring(stageManagerWindows windows: [CGRect], minimumThumbnail: Double = 16, last: Double? = nil) -> Self {
        let bounds = configuration.bounds
        let thumbnails = windows.filter { window in bounds.contains(window) && min(window.width, window.height) >= minimumThumbnail }
        let extents = thumbnails.compactMap { window -> Double? in
            let reach: (near: Double, far: Double) =
                switch stageManagerEdge {
                case .right: (bounds.maxX - window.maxX, bounds.maxX - window.minX)
                case .left, .up, .down, nil: (window.minX - bounds.minX, window.maxX - bounds.minX)
                }
            return reach.near < window.width && reach.far <= bounds.width / 4 ? reach.far : nil
        }
        var measured = self
        measured.stageManagerExtent = stageManagerEdge.flatMap { _ in extents.max() ?? last }
        return measured
    }
}
