public import CoreGraphics
internal import Darwin
internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct RubberBand: Hashable, Sendable {
    public static let standard = Self()

    public var resistance: Double = 0.075
    public var limit: Double? = nil

    public func offset(for overscroll: Double, dimension: Double) -> Double {
        let reach = limit ?? dimension
        return reach > 0 ? copysign(min(reach.nextDown, 1 / (1 / (resistance * abs(overscroll)) + 1 / reach)), overscroll) : 0
    }

    public func inverseOffset(for visualOffset: Double, dimension: Double) -> Double {
        let reach = limit ?? dimension
        let magnitude = min(abs(visualOffset), reach.nextDown)
        return reach > 0 ? copysign(min(magnitude / resistance / (1 - magnitude / reach), .greatestFiniteMagnitude), visualOffset) : 0
    }

    public func derivative(at overscroll: Double, dimension: Double) -> Double {
        let reach = limit ?? dimension
        let stretch = 1 + resistance * abs(overscroll) / reach
        return reach > 0 ? resistance / stretch / stretch : 0
    }

    public func clampedOffset(_ proposed: Double, within limits: ClosedRange<Double>, dimension: Double) -> Double {
        let boundary = min(max(proposed, limits.lowerBound), limits.upperBound)
        return boundary + offset(for: proposed - boundary, dimension: dimension)
    }

    public func clampedPoint(_ proposed: CGPoint, within limits: CGRect, viewport: CGSize) -> CGPoint {
        CGPoint(x: clampedOffset(proposed.x, within: limits.minX...limits.maxX, dimension: viewport.width), y: clampedOffset(proposed.y, within: limits.minY...limits.maxY, dimension: viewport.height))
    }
}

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

public struct VelocityEstimator: Equatable, Sendable {
    @TaggedCodable public enum Method: Hashable, Sendable {
        case window(seconds: Double = 0.08)
        case smoothed(weight: Double = 0.35, gap: Double = 0.2)
    }

    private struct Sample: Equatable, Sendable {
        let location: CGPoint
        let time: Double
        let velocity: CGVector?

        func velocity(to next: CGPoint, at time: Double) -> CGVector { CGVector(dx: (next.x - location.x) / (time - self.time), dy: (next.y - location.y) / (time - self.time)) }
    }

    private let method: Method
    private let samples: [Sample]

    private init(method: Method, samples: [Sample]) { (self.method, self.samples) = (method, samples) }

    public init(_ method: Method = .smoothed()) {
        let bounded: Method =
            switch method {
            case .window(let seconds): .window(seconds: max(0, seconds))
            case .smoothed(let weight, let gap): .smoothed(weight: weight.isFinite ? min(max(weight, 0), 1) : 1, gap: max(0, gap))
            }
        self.init(method: bounded, samples: [])
    }

    public var velocity: CGVector { samples.last?.velocity ?? .zero }

    public func recording(_ location: CGPoint, at time: Double) -> Self {
        switch (method, location.isFinite && time.isFinite) {
        case (.window, false): return self
        case (.smoothed, false): return Self(method: method, samples: [])
        case (.window(let span), true):
            let recent = samples.filter { sample in (time - span..<time).contains(sample.time) }
            let velocity = recent.first.flatMap { first in time - first.time > 1e-5 ? first.velocity(to: location, at: time) : nil }
            let isLater = samples.last.map { last in last.time <= time } ?? true
            return isLater ? Self(method: method, samples: recent + [Sample(location: location, time: time, velocity: velocity)]) : self
        case (.smoothed(let weight, let gap), true):
            let velocity = samples.last.flatMap { last -> CGVector? in
                let (elapsed, held, measured) = (time - last.time, last.velocity ?? .zero, last.velocity(to: location, at: time))
                let blended = CGVector(dx: (1 - weight) * held.dx + weight * measured.dx, dy: (1 - weight) * held.dy + weight * measured.dy)
                return elapsed > 0 && elapsed <= gap ? blended.finiteOrZero : nil
            }
            return Self(method: method, samples: [Sample(location: location, time: time, velocity: velocity)])
        }
    }

    public func velocity(releasedAt location: CGPoint, time: Double) -> CGVector? {
        let released = samples.last?.location == location ? self : recording(location, at: time)
        let rest: Double =
            switch method {
            case .window(let seconds): seconds
            case .smoothed(_, let gap): gap
            }
        return released.samples.last.flatMap { last in time - last.time > rest ? CGVector.zero : last.velocity }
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
