internal import Algorithms
public import CoreGraphics
internal import DequeModule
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
    }

    private let method: Method
    private let resolution: Duration
    private var history: Deque<Sample> = []
    private var latest: Sample?
    private var estimate: CGVector?

    public init(_ method: Method = .smoothed(), resolution: Duration = .microseconds(10)) {
        self.method = Method(span: max(.zero, method.span), weight: method.weight.map { weight in weight.isFinite ? min(max(weight, 0), 1) : 1 })
        self.resolution = max(.zero, resolution)
    }

    public var velocity: CGVector { estimate ?? .zero }

    public consuming func recording(_ location: CGPoint, at time: Duration, minimumSpan: Duration = .zero) -> Self {
        let cutoff = earliest(at: time)
        switch (method.weight, latest) {
        case (nil, _) where !location.isFinite: return self
        case (.some, _) where !location.isFinite:
            (latest, estimate) = (nil, nil)
            return self
        case (_, let last?) where time < last.time:
            estimate = method.weight == nil ? estimate : nil
            return self
        case (_, let last?) where last.time < cutoff:
            history.removeAll(keepingCapacity: true)
            latest = nil
        case (nil, let last?) where time > last.time:
            history.trimPrefix { $0.time < cutoff }
            history.append(last)
        default: break
        }
        estimate = (history.first ?? latest).flatMap { measured(from: $0, to: location, at: time, minimumSpan: minimumSpan) }
        latest = Sample(location: location, time: time)
        return self
    }

    public func velocity(releasedAt location: CGPoint, time: Duration) -> CGVector? {
        let cutoff = earliest(at: time)
        return switch latest {
        case let last? where time < last.time || !location.isFinite: nil
        case let last? where last.time < cutoff: location == last.location ? CGVector.zero : nil
        case let last? where location == last.location: estimate
        case let last?: measured(from: history.first { $0.time >= cutoff } ?? last, to: location, at: time, minimumSpan: .zero)
        case nil: nil
        }
    }

    private func earliest(at time: Duration) -> Duration {
        let (start, overflow) = time.attoseconds.subtractingReportingOverflow(method.span.attoseconds)
        return Duration(attoseconds: overflow ? .min : start)
    }

    private func measured(from sample: Sample, to location: CGPoint, at time: Duration, minimumSpan: Duration) -> CGVector? {
        let elapsed = time - sample.time
        switch elapsed {
        case _ where elapsed > resolution && elapsed >= minimumSpan:
            let seconds = elapsed / .seconds(1)
            let speed = CGVector(dx: (location.x - sample.location.x) / seconds, dy: (location.y - sample.location.y) / seconds)
            return speed.isFinite
                ? method.weight.map { weight in
                    let held = velocity
                    return CGVector(dx: (1 - weight) * held.dx + weight * speed.dx, dy: (1 - weight) * held.dy + weight * speed.dy)
                } ?? speed : nil
        default: return nil
        }
    }
}
