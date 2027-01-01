internal import Algorithms
public import CoreGraphics
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct VelocityEstimator: Equatable, Sendable {
    @DefaultedCodable public struct Method: Hashable, Sendable {
        @Seconds public var span: Duration = .milliseconds(80)
        public var weight: Double? = nil

        public static func window(_ span: Duration? = nil) -> Self { span.map { Self(span: $0) } ?? Self() }
        public static func smoothed(weight: Double = 0.35, gap: Duration = .milliseconds(200)) -> Self { Self(span: gap, weight: weight) }
    }

    private struct Sample: Equatable, Sendable {
        let location: CGPoint
        let time: Duration
        let velocity: CGVector?
    }

    private let method: Method
    private let resolution: Duration
    private var samples: [Sample] = []

    public init(_ method: Method = .smoothed(), resolution: Duration = .microseconds(10)) {
        self.method = Method(span: max(.zero, method.span), weight: method.weight.map { weight in weight.isFinite ? min(max(weight, 0), 1) : 1 })
        self.resolution = max(.zero, resolution)
    }

    public var velocity: CGVector { samples.last?.velocity ?? .zero }

    public consuming func recording(_ location: CGPoint, at time: Duration, minimumSpan: Duration = .zero) -> Self {
        let (last, span, resolution) = (samples.last, method.span, self.resolution)
        func measured(from sample: Sample) -> CGVector? {
            let elapsed = time - sample.time
            let seconds = elapsed / .seconds(1)
            let velocity = CGVector(dx: (location.x - sample.location.x) / seconds, dy: (location.y - sample.location.y) / seconds)
            return elapsed >= minimumSpan && elapsed > resolution && velocity.dx.isFinite && velocity.dy.isFinite ? velocity : nil
        }
        switch method.weight {
        case nil where location.isFinite && last.map({ last in last.time <= time }) != false:
            samples.removeLast(last?.time == time ? 1 : 0)
            samples.removeSubrange(..<samples.partitioningIndex { sample in time <= sample.time + span })
            samples.append(Sample(location: location, time: time, velocity: samples.first.flatMap(measured)))
            return self
        case nil: return self
        case let weight?:
            let held = last?.velocity ?? .zero
            let velocity = last.flatMap { last in time <= last.time + span ? measured(from: last) : nil }
            let blended = velocity.map { velocity in CGVector(dx: (1 - weight) * held.dx + weight * velocity.dx, dy: (1 - weight) * held.dy + weight * velocity.dy) }
            let latest = last.flatMap { last in time < last.time ? Sample(location: last.location, time: last.time, velocity: nil) : nil }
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
