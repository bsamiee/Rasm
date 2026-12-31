internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerTransfer: Equatable, Sendable {
    static let pointRate = 96.0
    static let normalizationRate = 67.0
    static let minimumInput = 1 / Double.fixedPointScale

    public var curve: AccelerationCurve
    public let resolution: Double
    public let reportRate: Double?
    public let fixedMultiplier: Double

    public init(_ curve: AccelerationCurve, resolution: Double, reportRate: Double? = nil, fixedMultiplier: Double = 1) throws(PointerError) {
        try Range.positive.check(resolution, reportRate, fixedMultiplier)
        (self.curve, self.resolution, self.reportRate, self.fixedMultiplier) = (curve, resolution, reportRate, fixedMultiplier)
    }

    public func displacement(for counts: SIMD2<Double>, elapsed: Duration?) throws(PointerError) -> SIMD2<Double> {
        let seconds = try elapsed?.forward.secondCount
        let magnitude = try hypot(counts.x, counts.y).finite.rounded(.down)
        let moved = try counts == .zero ? SIMD2<Double>.zero : counts * pointsPerCount(for: magnitude, correction: correction(over: seconds))
        return try SIMD2(moved.x.finite, moved.y.finite)
    }

    func correction(over seconds: Double?) throws(PointerError) -> Double {
        switch (fixedMultiplier, reportRate, seconds) {
        case (1, nil, _): 1
        case (1, _?, nil): throw .missingInterval
        case (1, let rate?, let seconds?): min(1, 1 / (rate * seconds))
        case (_, _, _): fixedMultiplier
        }
    }

    func input(for count: Double, correction: Double) -> Double { max(Self.minimumInput, count * correction) * Self.normalizationRate / resolution }

    func pointsPerCount(for count: Double, correction: Double) -> Double {
        let input = input(for: count, correction: correction)
        return Self.pointRate / resolution * curve(input) / input
    }

    static func wholeReports(_ counts: Double) -> [(count: Double, share: Double)] {
        let counts = max(1, counts)
        let whole = counts.rounded(.down)
        let fraction = counts - whole
        return switch fraction {
        case 0: [(whole, 1)]
        case 0..<1: [(whole, (1 - fraction) * whole / counts), (whole + 1, fraction * (whole + 1) / counts)]
        default: []
        }
    }
}
