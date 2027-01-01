internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerTransfer: Equatable, Sendable {
    public var curve: AccelerationCurve
    public let scale: AccelerationCurve.Scale
    public let resolution: Double
    public let reportRate: Double?
    public let fixedMultiplier: Double

    public init(_ curve: AccelerationCurve, resolution: Double, reportRate: Double? = nil, fixedMultiplier: Double = 1, scale: AccelerationCurve.Scale = .init()) throws(PointerError) {
        try Range.positive.check(resolution, reportRate, fixedMultiplier, scale.pointsPerInch, scale.frameRate)
        self.scale = scale
        (self.curve, self.resolution, self.reportRate, self.fixedMultiplier) = (curve, resolution, reportRate, fixedMultiplier)
    }

    public func displacement(for counts: SIMD2<Double>, elapsed: Duration?) throws(PointerError) -> SIMD2<Double> {
        let seconds = try elapsed?.forward.secondCount
        let magnitude = try hypot(counts.x, counts.y).finite.rounded(.down)
        let moved = try counts == .zero ? SIMD2<Double>.zero : counts * curve.gain(at: input(for: magnitude, correction: correction(over: seconds)), scale: pointsPerCount)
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

    var pointsPerCount: Double { scale.pointsPerInch / resolution }

    func input(for count: Double, correction: Double) -> Double { max(1 / Double.fixedPointScale, count * correction) * scale.frameRate / resolution }

    static func wholeReports(_ counts: Double, input: (Double) -> Double) -> (whole: Double, samples: [(input: Double, share: Double)]) {
        let counts = max(1, counts)
        let whole = counts.rounded(.down)
        let fraction = counts - whole
        return switch fraction {
        case 0: (whole, [(input(whole), 1)])
        case 0..<1: (whole, [(input(whole), (1 - fraction) * whole / counts), (input(whole + 1), fraction * (whole + 1) / counts)])
        default: (whole, [])
        }
    }
}
