public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public struct PaddingInsets: Hashable, Codable, Sendable {
    public static let zero = uniform(0)

    public let top: Double
    public let bottom: Double
    public let left: Double
    public let right: Double

    public init(top: Double, bottom: Double, left: Double, right: Double) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public static func uniform(_ inset: Double) -> Self { Self(top: inset, bottom: inset, left: inset, right: inset) }

    func insetting(_ rect: CGRect, minimumSize: CGSize = .zero) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY + top, width: max(minimumSize.width, rect.width - left - right), height: max(minimumSize.height, rect.height - top - bottom))
    }
}

public struct PaddingPolicy: Hashable, Codable, Sendable {
    public static let standard = Self()

    public let outer: PaddingInsets
    public let externalBar: Double
    public let windowGap: Double
    public let ignoreNotch: Bool
    public let minimumDiagonalInches: Double
    public let stageManagerStrip: ClosedRange<Double>
    public let skipInnerGapForCentering: Bool

    public init(
        outer: PaddingInsets = .zero, externalBar: Double = 0, windowGap: Double = 0, ignoreNotch: Bool = false, minimumDiagonalInches: Double = 0, stageManagerStrip: ClosedRange<Double> = 50...250,
        skipInnerGapForCentering: Bool = true
    ) {
        self.outer = outer
        self.externalBar = externalBar
        self.windowGap = windowGap
        self.ignoreNotch = ignoreNotch
        self.minimumDiagonalInches = minimumDiagonalInches
        self.stageManagerStrip = stageManagerStrip
        self.skipInnerGapForCentering = skipInnerGapForCentering
    }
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
