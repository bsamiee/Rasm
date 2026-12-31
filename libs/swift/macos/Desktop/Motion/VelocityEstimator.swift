internal import Algorithms
public import CoreGraphics
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct VelocityEstimator: Equatable, Sendable {
    @DefaultedCodable public struct Method: Hashable, Sendable {
        @Seconds public var span: Duration = .milliseconds(80)
        public var weight: Double? = nil

        public static func window(_ span: Duration = .milliseconds(80)) -> Self { Self(span: span) }

        public static func smoothed(weight: Double = 0.35, gap: Duration = .milliseconds(200)) -> Self { Self(span: gap, weight: weight) }
    }

    private struct Sample: Equatable, Sendable {
        let location: CGPoint
        let time: Duration
        var velocity: CGVector? = nil

        func velocity(to next: CGPoint, at time: Duration, minimumSpan: Duration) -> CGVector? {
            let elapsed = time - self.time
            let seconds = elapsed / .seconds(1)
            let velocity = CGVector(dx: (next.x - location.x) / seconds, dy: (next.y - location.y) / seconds)
            return elapsed >= minimumSpan && seconds > 1e-5 && velocity.dx.isFinite && velocity.dy.isFinite ? velocity : nil
        }
    }

    private let method: Method
    private var samples: [Sample] = []

    public init(_ method: Method = .smoothed()) { self.method = Method(span: max(.zero, method.span), weight: method.weight.map { weight in weight.isFinite ? min(max(weight, 0), 1) : 1 }) }

    public var velocity: CGVector { samples.last?.velocity ?? .zero }

    public consuming func recording(_ location: CGPoint, at time: Duration, minimumSpan: Duration = .zero) -> Self {
        let (last, span) = (samples.last, method.span)
        switch method.weight {
        case nil where location.isFinite && last.map({ last in last.time <= time }) != false:
            samples.removeSubrange(samples.partitioningIndex { sample in sample.time >= time }...)
            samples.removeSubrange(..<samples.partitioningIndex { sample in time <= sample.time + span })
            samples.append(Sample(location: location, time: time, velocity: samples.first?.velocity(to: location, at: time, minimumSpan: minimumSpan)))
            return self
        case nil: return self
        case let weight?:
            let held = last?.velocity ?? .zero
            let measured = last.flatMap { last in time <= last.time + span ? last.velocity(to: location, at: time, minimumSpan: minimumSpan) : nil }
            let blended = measured.map { measured in CGVector(dx: (1 - weight) * held.dx + weight * measured.dx, dy: (1 - weight) * held.dy + weight * measured.dy) }
            let latest = last.flatMap { last in time < last.time ? Sample(location: last.location, time: last.time) : nil }
            samples = location.isFinite ? [latest ?? Sample(location: location, time: time, velocity: blended)] : []
            return self
        }
    }

    public func velocity(releasedAt location: CGPoint, time: Duration) -> CGVector? {
        samples.last.flatMap { last -> CGVector? in
            switch location {
            case _ where time < last.time: nil
            case last.location: time <= last.time + method.span ? last.velocity : CGVector.zero
            default: location.isFinite ? recording(location, at: time).samples.last?.velocity : nil
            }
        }
    }
}
