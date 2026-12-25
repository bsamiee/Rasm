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
    public static let standard = Self()

    @Init(default: PaddingInsets.zero) public let outer: PaddingInsets
    @Init(default: 0.0) public let externalBar: Double
    @Init(default: 0.0) public let windowGap: Double
    @Init(default: false) public let ignoreNotch: Bool
    @Init(default: 0.0) public let minimumDiagonalInches: Double
    @Init(default: 50.0...250.0) public let stageManagerStrip: ClosedRange<Double>
    @Init(default: true) public let skipInnerGapForCentering: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    public func paddedBounds(using policy: PaddingPolicy, stageManager: (edge: DisplayDirection, width: Double)? = nil) -> CGRect {
        let base = policy.ignoreNotch ? bounds : usableBounds
        let strip = { (side: DisplayDirection) -> Double in
            stageManager.map { manager in manager.edge == side ? min(max(manager.width, policy.stageManagerStrip.lowerBound), policy.stageManagerStrip.upperBound) : 0 } ?? 0
        }
        return diagonalInches >= policy.minimumDiagonalInches
            ? PaddingInsets(
                top: policy.outer.top + policy.externalBar + strip(.up), bottom: policy.outer.bottom + strip(.down), left: policy.outer.left + strip(.left), right: policy.outer.right + strip(.right)
            ).insetting(base) : base
    }
}
