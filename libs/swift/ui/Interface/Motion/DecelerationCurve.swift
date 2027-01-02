public import CoreGraphics
internal import Darwin
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DecelerationCurve: Hashable, Sendable {
    public static let normal = Self(rate: defaultRate)
    public static let fast = Self(rate: 0.99)
    public static let defaultRate = 0.998
    public static let defaultStopThreshold = 0.5

    private let decayConstant: Double

    public init(rate: Double = Self.defaultRate) {
        let perMillisecond = rate.isFinite ? min(max(.leastNormalMagnitude, rate), 1.nextDown) : Self.defaultRate
        decayConstant = -log(perMillisecond) * (Duration.seconds(1) / .milliseconds(1))
    }

    public func velocity<Value: VectorArithmetic>(_ initial: Value, at elapsed: Double) -> Value { initial.scaled(by: exp(-decayConstant * max(0, elapsed))) }

    public func restingDisplacement<Value: VectorArithmetic>(_ initial: Value) -> Value { initial.scaled(by: 1 / decayConstant) }

    public func displacement<Value: VectorArithmetic>(_ initial: Value, at elapsed: Double) -> Value { initial.scaled(by: -expm1(-decayConstant * max(0, elapsed)) / decayConstant) }

    public func velocity(_ initial: CGVector, at elapsed: Double) -> CGVector {
        let speed = velocity(AnimatablePair(initial.dx, initial.dy), at: elapsed)
        return CGVector(dx: speed.first, dy: speed.second)
    }

    public func displacement(_ initial: CGVector, at elapsed: Double) -> CGSize {
        let offset = displacement(AnimatablePair(initial.dx, initial.dy), at: elapsed)
        return CGSize(width: offset.first, height: offset.second)
    }

    public func duration(initialVelocity: Double, stopThreshold: Double = Self.defaultStopThreshold) -> Double {
        let speed = abs(initialVelocity)
        switch stopThreshold {
        case 0 where speed.isFinite && speed > 0: return .infinity
        case 0... where speed.isFinite && speed > stopThreshold:
            let excess = (speed - stopThreshold) / stopThreshold
            return (excess.isFinite ? log1p(excess) : log(speed) - log(stopThreshold)) / decayConstant
        default: return 0
        }
    }

    public func duration(initialVelocity: CGVector, stopThreshold: Double = Self.defaultStopThreshold) -> Double {
        let (x, y) = (Double(initialVelocity.dx), Double(initialVelocity.dy))
        let speed = hypot(x, y)
        switch speed {
        case .infinity where x.isFinite && y.isFinite && stopThreshold == 0: return .infinity
        case .infinity where x.isFinite && y.isFinite && stopThreshold > 0 && stopThreshold.isFinite:
            let scale = max(abs(x), abs(y))
            return (log(scale) - log(stopThreshold) + log(hypot(x / scale, y / scale))) / decayConstant
        default: return duration(initialVelocity: speed, stopThreshold: stopThreshold)
        }
    }

    public func arrival(at displacement: Double, initialVelocity: Double) -> (time: Double, velocity: Double)? {
        switch displacement {
        case _ where !displacement.isFinite || !initialVelocity.isFinite || initialVelocity == 0: return nil
        case 0: return (0, initialVelocity)
        case _ where displacement.sign != initialVelocity.sign: return nil
        default:
            let limit = restingDisplacement(initialVelocity)
            let fraction = limit.isFinite ? displacement / limit : displacement / initialVelocity * decayConstant
            return (0..<1).contains(fraction) ? (-log1p(-fraction) / decayConstant, initialVelocity * (1 - fraction)) : nil
        }
    }
}
