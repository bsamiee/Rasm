public import CoreGraphics
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PaddingInsets: Hashable, Codable, Sendable {
    public static let zero = uniform(0)

    public let top: Double
    public let bottom: Double
    public let left: Double
    public let right: Double

    public static func uniform(_ inset: Double) -> Self { Self(top: inset, bottom: inset, left: inset, right: inset) }

    func insetting(_ rect: CGRect, minimumSize: CGSize = .zero) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY + top, width: max(minimumSize.width, rect.width - left - right), height: max(minimumSize.height, rect.height - top - bottom))
    }
}

@MemberwiseInit(.public) public struct PaddingPolicy: Hashable, Codable, Sendable {
    public var outer: PaddingInsets = .zero
    public var externalBar: Double = 0
    public var windowGap: Double = 0
    public var ignoreNotch: Bool = false
    public var minimumDiagonalInches: Double = 0
    public var stageManagerStrip: Double = 190
    public var skipInnerGapForCentering: Bool = true
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    public func paddedBounds(using policy: PaddingPolicy = PaddingPolicy()) -> CGRect {
        let base = policy.ignoreNotch ? configuration.bounds : usableBounds
        let strip = { (edge: DisplayDirection) in edge == stageManagerEdge ? policy.stageManagerStrip : 0 }
        return configuration.diagonalInches >= policy.minimumDiagonalInches
            ? PaddingInsets(top: policy.outer.top + policy.externalBar, bottom: policy.outer.bottom, left: policy.outer.left + strip(.left), right: policy.outer.right + strip(.right)).insetting(base)
            : base
    }
}
