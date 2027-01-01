internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerTransfer: Codable, Equatable, Sendable {
    struct Reports: Sendable {
        let whole: Double
        let input: Double
        let next: (input: Double, share: Double, prior: Double)?

        init(whole: Double = 1, input: Double, next: (input: Double, share: Double, prior: Double)? = nil) throws(PointerError) {
            try Range.positive.check(input, next?.input)
            (self.whole, self.input, self.next) = (whole, input, next)
        }

        func gains(using curve: AccelerationCurve, scale: Double) -> (first: Double, average: Double) {
            let first = curve.gain(at: input, scale: scale)
            let average = next.map { next in
                let second = curve.gain(at: next.input, scale: scale)
                let delta = second - first
                return switch delta {
                case _ where !delta.isFinite: (first * next.prior).addingProduct(next.share, second)
                default: next.prior < next.share ? second.addingProduct(-next.prior, delta) : first.addingProduct(next.share, delta)
                }
            }
            return (first, average ?? first)
        }
    }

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

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            fields.decode(forKey: .curve), resolution: fields.decode(forKey: .resolution), reportRate: fields.decodeIfPresent(Double.self, forKey: .reportRate),
            fixedMultiplier: fields.decode(forKey: .fixedMultiplier), scale: fields.decode(forKey: .scale))
    }

    public func displacement(for counts: SIMD2<Double>, elapsed: Duration?) throws(PointerError) -> SIMD2<Double> {
        let seconds = try elapsed?.forward.secondCount
        let magnitude = try hypot(counts.x, counts.y).finite.rounded(.down)
        switch counts {
        case .zero: return .zero
        default:
            let speed = try input(for: magnitude, correction: correction(over: seconds)).finite
            let moved = counts * curve.gain(at: speed, scale: pointsPerCount)
            return try SIMD2(moved.x.finite, moved.y.finite)
        }
    }

    func correction(over seconds: Double?) throws(PointerError) -> Double {
        switch (fixedMultiplier, reportRate, seconds) {
        case (1, nil, _): 1
        case (1, _?, nil): throw .missingInterval
        case (1, let rate?, let seconds?): min(1, (1 / rate) / seconds)
        case (_, _, _): fixedMultiplier
        }
    }

    var pointsPerCount: Double { scale.pointsPerInch / resolution }

    func input(for count: Double, correction: Double) -> Double { max(1 / Double.fixedPointScale, count * correction).scaled(by: scale.frameRate, dividedBy: resolution) }

    func reports(for counts: Double, correction: Double) throws(PointerError) -> Reports {
        let counts = max(1, counts)
        let whole = counts.rounded(.down)
        let fraction = counts - whole
        let next = fraction == 0 ? nil : (input(for: whole + 1, correction: correction), fraction * (whole + 1) / counts, (1 - fraction) * whole / counts)
        return try Reports(whole: whole, input: input(for: whole, correction: correction), next: next)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double {
    func scaled(by factor: Double, dividedBy divisor: Double) -> Double {
        let product = self * factor
        return switch product {
        case _ where !product.isNormal && isFinite && factor.isFinite && divisor.isFinite && self != 0 && factor != 0 && divisor != 0:
            Double(sign: (product / divisor).sign, exponent: exponent + factor.exponent - divisor.exponent, significand: significand * factor.significand / divisor.significand)
        default: product / divisor
        }
    }
}
