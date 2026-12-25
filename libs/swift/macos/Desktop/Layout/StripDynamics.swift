internal import Darwin
internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DecelerationCurve: Equatable, Sendable {
    public static let defaultRate = 0.998

    private let decayConstant: Double

    public init(rate: Double = Self.defaultRate) { decayConstant = -1000 * log(min(max(.leastNormalMagnitude, rate), 1.nextDown)) }

    public func velocity(_ initial: Double, at elapsed: Double) -> Double { initial * exp(-decayConstant * max(0, elapsed)) }

    public func displacement(_ initial: Double, at elapsed: Double) -> Double { initial / decayConstant * -expm1(-decayConstant * max(0, elapsed)) }

    public func duration(initialVelocity: Double, stopThreshold: Double = 0.5) -> Double {
        let speed = abs(initialVelocity)
        return speed.isFinite && stopThreshold >= 0 && speed > stopThreshold ? (log(speed) - log(stopThreshold)) / decayConstant : 0
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct StripDynamicsPolicy: Hashable, Sendable {
    public var response: Double = 0.35
    public var dampingRatio: Double = 1
    public var settlingThreshold: Double = 0.25
    public var decelerationRate: Double = DecelerationCurve.defaultRate
    public var velocityHistoryWindow: Double = 0.08
    public var overscrollLimit: Double = 120
    public var overscrollRubberBandFactor: Double = 0.55

    public var spring: Spring { Spring(response: max(0.01, response), dampingRatio: max(0.05, dampingRatio)) }

    public func settlingDuration(from start: Double, to end: Double, velocity: Double) -> Double {
        spring.settlingDuration(fromValue: start, toValue: end, initialVelocity: velocity, epsilon: max(1e-4, settlingThreshold))
    }

    public var deceleration: DecelerationCurve { DecelerationCurve(rate: decelerationRate) }

    public func rubberBand(_ offset: Double, within range: ClosedRange<Double>) -> Double {
        let boundary = min(max(range.lowerBound, offset), range.upperBound)
        let excess = (offset - boundary) * overscrollRubberBandFactor
        return boundary + excess / (1 + abs(excess) / max(.leastNormalMagnitude, overscrollLimit))
    }
}

public struct SwipeVelocityTracker: Hashable, Sendable {
    private struct Sample: Hashable {
        let position: Double
        let time: Double
    }

    private let samples: [Sample]
    private let window: Double

    private init(samples: [Sample], window: Double) { (self.samples, self.window) = (samples, window) }

    public init(window: Double = StripDynamicsPolicy().velocityHistoryWindow) { self.init(samples: [], window: max(0, window)) }

    public func recording(position: Double, at time: Double) -> Self {
        position.isFinite && time.isFinite && samples.last.map({ last in last.time <= time }) ?? true
            ? Self(samples: samples.filter { sample in (time - window..<time).contains(sample.time) } + [Sample(position: position, time: time)], window: window) : self
    }

    public func velocity(releasedAt position: Double, time: Double, fallback: Double = 0) -> Double {
        let samples = samples.last?.position == position ? samples : recording(position: position, at: time).samples
        return switch (samples.first, samples.last) {
        case (_, let last?) where time - last.time > window: 0
        case (let first?, let last?) where last.time - first.time > 1e-5: (last.position - first.position) / (last.time - first.time)
        case (_, _): fallback
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Spring {
    public func motionSample<Value: VectorArithmetic>(from position: Value, to target: Value, velocity initialVelocity: Value, at time: TimeInterval) -> (position: Value, velocity: Value) {
        let (elapsed, displacement, frequency) = (max(0, time), target - position, 2 * .pi / response)
        let acceleration = displacement.scaled(by: frequency * frequency) - initialVelocity.scaled(by: 2 * dampingRatio * frequency)
        return switch (elapsed, dampingRatio) {
        case (0, _): (position, initialVelocity)
        case (_, ...1): (position + value(target: displacement, initialVelocity: initialVelocity, time: elapsed), velocity(target: displacement, initialVelocity: initialVelocity, time: elapsed))
        case (_, _):
            (
                position + value(target: displacement, initialVelocity: initialVelocity, time: elapsed),
                initialVelocity + value(target: .zero - initialVelocity, initialVelocity: acceleration, time: elapsed)
            )
        }
    }
}
