internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct WheelSubdivision: Equatable, Sendable {
    public enum Delivery: Equatable, Sendable {
        case eachCount
        case wholeSteps
    }

    public let nativePerTurn: Int
    public let countsPerTurn: Int
    public let delivery: Delivery
    private let remainder: Int128

    public init(nativePerTurn: Int, countsPerTurn: Int, delivery: Delivery) throws(PointerError) {
        try Range.positive.check(Double(nativePerTurn), Double(countsPerTurn))
        self.init(nativePerTurn: nativePerTurn, countsPerTurn: countsPerTurn, delivery: delivery, remainder: 0)
    }

    public var incrementsPerTurn: Int { delivery == .eachCount ? countsPerTurn : nativePerTurn }
    public var stepsPerIncrement: Double { Double(nativePerTurn) / Double(incrementsPerTurn) }

    public func suggestion(
        near distance: Double, multipleOf base: Int, within limits: ClosedRange<Double> = Double.leastNonzeroMagnitude...Double.greatestFiniteMagnitude
    ) throws(PointerError) -> Double? {
        try Range.positive.check(distance, Double(base))
        let units = incrementsPerTurn / Self.commonDivisor(incrementsPerTurn, nativePerTurn)
        let interval = Double(Int128(base) * Int128(units / Self.commonDivisor(units, base)))
        let (first, last) = (max(1, (limits.lowerBound / interval).rounded(.up)), (limits.upperBound / interval).rounded(.down))
        return first <= last ? (first...last).clamping((distance / interval).rounded()) * interval : nil
    }

    public func receiving(_ count: Int64) -> (subdivision: Self, steps: Double) {
        let numerator = remainder + Int128(count) * Int128(nativePerTurn)
        let (quotient, rest) = numerator.quotientAndRemainder(dividingBy: Int128(countsPerTurn))
        switch delivery {
        case .eachCount: return (self, Double(numerator) / Double(countsPerTurn))
        case .wholeSteps: return (Self(nativePerTurn: nativePerTurn, countsPerTurn: countsPerTurn, delivery: delivery, remainder: rest), Double(quotient))
        }
    }

    private static func commonDivisor(_ left: Int, _ right: Int) -> Int { right == 0 ? left : commonDivisor(right, left % right) }
}
