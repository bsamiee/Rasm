internal import Encoding
internal import Foundation
package import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct StripDynamicsPolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let response: Double
    public let dampingRatio: Double
    public let settlingThreshold: Double
    public let decelerationRate: Double
    public let velocityHistoryWindow: Double
    public let overscrollLimit: Double
    public let overscrollRubberBandFactor: Double

    // --- [INITIALIZATION]

    public static let standard = Self()

    public init(
        response: Double? = nil, dampingRatio: Double? = nil, settlingThreshold: Double? = nil, decelerationRate: Double? = nil, velocityHistoryWindow: Double? = nil, overscrollLimit: Double? = nil,
        overscrollRubberBandFactor: Double? = nil
    ) {
        self.response = max(0.01, response ?? 0.35)
        self.dampingRatio = max(0.05, dampingRatio ?? 1)
        self.settlingThreshold = max(1e-4, settlingThreshold ?? 0.25)
        self.decelerationRate = min(max(0.9, decelerationRate ?? DecelerationCurve.defaultRate), 0.9999)
        self.velocityHistoryWindow = max(0.01, velocityHistoryWindow ?? 0.08)
        self.overscrollLimit = max(1, overscrollLimit ?? 120)
        self.overscrollRubberBandFactor = min(max(0.05, overscrollRubberBandFactor ?? 0.55), 1)
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        try self.init(
            response: fields.decodeField(forKey: .response), dampingRatio: fields.decodeField(forKey: .dampingRatio), settlingThreshold: fields.decodeField(forKey: .settlingThreshold),
            decelerationRate: fields.decodeField(forKey: .decelerationRate), velocityHistoryWindow: fields.decodeField(forKey: .velocityHistoryWindow),
            overscrollLimit: fields.decodeField(forKey: .overscrollLimit), overscrollRubberBandFactor: fields.decodeField(forKey: .overscrollRubberBandFactor))
    }

    // --- [SPRING]

    public var angularFrequency: Double { 2 * .pi / response }

    private var spring: Spring { Spring(response: response, dampingRatio: dampingRatio) }

    public func spring(displacement: Double, velocity: Double, at time: Double) -> (displacement: Double, velocity: Double) {
        let sample = spring.motionSample(from: displacement, to: 0, velocity: velocity, at: time)
        return (sample.position, sample.velocity)
    }

    public func springDuration(displacement: Double, velocity: Double) -> Double {
        let spring = spring
        let frequency = angularFrequency
        let settled = { (time: Double) -> Bool in
            let sample = spring.motionSample(from: displacement, to: 0, velocity: velocity, at: time)
            return hypot(sample.position, sample.velocity / frequency) <= settlingThreshold
        }
        let bound = sequence(first: 0.0) { time in max(response, time * 2) }.first { time in !time.isFinite || settled(time) } ?? .infinity
        let precision = 1e-4
        let halvings = bound.isFinite && bound > precision ? Int((log2(bound) - log2(precision)).rounded(.up)) : 0
        return (0..<halvings).reduce((lower: 0.0, upper: bound)) { bracket, _ in
            let middle = bracket.lower + (bracket.upper - bracket.lower) / 2
            return settled(middle) ? (bracket.lower, middle) : (middle, bracket.upper)
        }.upper
    }

    // --- [COAST]

    private var deceleration: DecelerationCurve { DecelerationCurve(rate: decelerationRate) }

    public func coast(velocity: Double, at time: Double) -> (travel: Double, velocity: Double) {
        let curve = deceleration
        return (curve.displacement(velocity, at: time), curve.velocity(velocity, at: time))
    }

    public func coastDuration(velocity: Double, stopThreshold: Double = 0.5) -> Double { deceleration.duration(initialVelocity: velocity, stopThreshold: stopThreshold) }

    // --- [OVERSCROLL]

    public func rubberBand(_ offset: Double, within range: ClosedRange<Double>) -> Double {
        let boundary = min(max(range.lowerBound, offset), range.upperBound)
        let excess = (offset - boundary) * overscrollRubberBandFactor
        return boundary + excess / (1 + abs(excess) / overscrollLimit)
    }
}

public struct SwipeVelocityTracker: Hashable, Sendable {
    // --- [PROPERTIES]

    public struct Sample: Hashable, Sendable {
        public let position: Double
        public let time: Double
    }

    public let samples: [Sample]
    public let windowDuration: Double

    // --- [SAMPLING]

    public var estimatedVelocity: Double {
        switch (samples.first, samples.last) {
        case (let first?, let last?) where last.time - first.time > 1e-5: (last.position - first.position) / (last.time - first.time)
        default: 0
        }
    }

    public func recording(position: Double, at time: Double) -> Self {
        switch (position.isFinite, time.isFinite, samples.last) {
        case (true, true, let last?) where last.time > time: self
        case (true, true, _):
            Self(samples: samples.filter { sample in sample.time >= time - windowDuration && sample.time < time } + [Sample(position: position, time: time)], windowDuration: windowDuration)
        case (_, _, _): self
        }
    }

    package func velocity(releasedAt time: Double, fallback: Double) -> Double {
        switch (samples.first, samples.last) {
        case (_, let last?) where time.isFinite && time - last.time > windowDuration: 0
        case (let first?, let last?) where last.time > first.time: estimatedVelocity
        case (_, _): fallback.isFinite ? fallback : 0
        }
    }
}

extension SwipeVelocityTracker { public init(policy: StripDynamicsPolicy = .standard) { self.init(samples: [], windowDuration: policy.velocityHistoryWindow) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Spring {
    package func motionSample<Value: VectorArithmetic>(from position: Value, to target: Value, velocity initialVelocity: Value, at time: TimeInterval) -> (position: Value, velocity: Value) {
        let elapsed = max(0, time)
        let displacement = target - position
        let currentVelocity: Value =
            switch (elapsed, dampingRatio) {
            case (0, _): initialVelocity
            case (_, ...1): velocity(target: displacement, initialVelocity: initialVelocity, time: elapsed)
            default:
                {
                    let angularFrequency = 2 * .pi / response
                    let acceleration = displacement.scaled(by: angularFrequency * angularFrequency) - initialVelocity.scaled(by: 2 * dampingRatio * angularFrequency)
                    return initialVelocity + value(target: .zero - initialVelocity, initialVelocity: acceleration, time: elapsed)
                }()
            }
        return (elapsed == 0 ? position : position + value(target: displacement, initialVelocity: initialVelocity, time: elapsed), currentVelocity)
    }
}
