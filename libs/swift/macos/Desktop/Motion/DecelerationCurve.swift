internal import Darwin

// --- [TYPES] ---------------------------------------------------------------------------

public struct DecelerationCurve: Equatable, Sendable {
    public static let defaultRate = 0.998

    private let decayConstant: Double

    public init(rate: Double = Self.defaultRate) { decayConstant = -1000 * log(rate.isFinite ? min(max(.leastNormalMagnitude, rate), 1.nextDown) : Self.defaultRate) }

    public func velocity(_ initial: Double, at elapsed: Double) -> Double { initial * exp(-decayConstant * max(0, elapsed)) }

    public func displacement(_ initial: Double, at elapsed: Double) -> Double { initial * (-expm1(-decayConstant * max(0, elapsed)) / decayConstant) }

    public func duration(initialVelocity: Double, stopThreshold: Double = 0.5) -> Double {
        let speed = abs(initialVelocity)
        return speed.isFinite && stopThreshold >= 0 && speed > stopThreshold ? (log(speed) - log(stopThreshold)) / decayConstant : 0
    }

    public func arrival(at displacement: Double, initialVelocity: Double) -> (time: Double, velocity: Double)? {
        let limit = initialVelocity / decayConstant
        let fraction = limit.isFinite ? displacement / limit : displacement / initialVelocity * decayConstant
        return displacement.isFinite && initialVelocity.isFinite && initialVelocity != 0 && (0..<1).contains(fraction)
            ? (-log1p(-fraction) / decayConstant, initialVelocity * (1 - fraction)) : nil
    }
}
