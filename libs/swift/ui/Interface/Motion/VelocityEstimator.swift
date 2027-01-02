internal import Algorithms
public import CoreGraphics
internal import DequeModule
public import Encoding
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable public struct VelocityEstimation: Hashable, Sendable {
    @Seconds public var span: Duration = .milliseconds(80)
    public var weight: Double? = nil

    public static func window(_ span: Duration? = nil) -> Self { span.map { Self(span: $0) } ?? Self() }
    public static func smoothed(weight: Double = 0.35, gap: Duration = .milliseconds(200)) -> Self { Self(span: gap, weight: weight) }
}

public struct VelocityEstimator<Value: VectorArithmetic & Sendable>: Equatable, Sendable {
    private struct Sample: Equatable, Sendable {
        let value: Value
        let time: Duration
    }

    private let span: Duration
    private let weight: Double?
    private let resolution: Duration
    private var history: Deque<Sample> = []
    private var estimate: Value?

    public init(_ method: VelocityEstimation = .smoothed(), resolution: Duration = .microseconds(10)) {
        span = max(.zero, method.span)
        weight = method.weight.map { $0.isFinite ? min(max($0, 0), 1) : 1 }
        self.resolution = max(.zero, resolution)
    }

    public var rate: Value { estimate ?? .zero }

    public consuming func recording(value: Value, at time: Duration, minimumSpan: Duration = .zero) -> Self {
        let cutoff = earliest(at: time)
        switch history.last {
        case _ where !value.magnitudeSquared.isFinite: (history, estimate) = weight == nil ? (history, estimate) : ([], nil)
        case let last? where time < last.time: estimate = weight == nil ? estimate : nil
        case let last? where time == last.time:
            history[history.index(before: history.endIndex)] = Sample(value: value, time: time)
            estimate = history.first.flatMap { measured(from: $0, to: value, at: time, minimumSpan: minimumSpan) }
        case .some, nil:
            history.trimPrefix { $0.time < cutoff }
            estimate = history.first.flatMap { measured(from: $0, to: value, at: time, minimumSpan: minimumSpan) }
            history.removeFirst(weight == nil ? 0 : history.count)
            history.append(Sample(value: value, time: time))
        }
        return self
    }

    public func rate(releasedAt value: Value, time: Duration) -> Value? {
        let cutoff = earliest(at: time)
        return switch history.last {
        case let last? where time < last.time || !value.magnitudeSquared.isFinite: nil
        case let last? where last.time < cutoff: value == last.value ? .zero : nil
        case let last? where value == last.value: estimate
        case let last?: measured(from: history.first { $0.time >= cutoff } ?? last, to: value, at: time, minimumSpan: .zero)
        case nil: nil
        }
    }

    private func earliest(at time: Duration) -> Duration {
        let (start, overflow) = time.attoseconds.subtractingReportingOverflow(span.attoseconds)
        return Duration(attoseconds: overflow ? .min : start)
    }

    private func measured(from sample: Sample, to value: Value, at time: Duration, minimumSpan: Duration) -> Value? {
        let elapsed = time - sample.time
        switch elapsed {
        case _ where elapsed > resolution && elapsed >= minimumSpan:
            let speed = (value - sample.value).scaled(by: Duration.seconds(1) / elapsed)
            return speed.magnitudeSquared.isFinite ? weight.map { rate.scaled(by: 1 - $0) + speed.scaled(by: $0) } ?? speed : nil
        default: return nil
        }
    }
}

extension VelocityEstimator where Value == CGPoint.AnimatableData {
    public var velocity: CGVector { CGVector(dx: rate.first, dy: rate.second) }

    public consuming func recording(_ location: CGPoint, at time: Duration, minimumSpan: Duration = .zero) -> Self { recording(value: location.animatableData, at: time, minimumSpan: minimumSpan) }

    public func velocity(releasedAt location: CGPoint, time: Duration) -> CGVector? { rate(releasedAt: location.animatableData, time: time).map { CGVector(dx: $0.first, dy: $0.second) } }
}
