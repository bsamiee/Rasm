internal import Algorithms
internal import CoreGraphics
internal import Darwin
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct PointerPath: Sendable {
    struct Drawing: Sendable {
        let start: PhysicalEvent
        let context: RuleContext
        private(set) var points: [SIMD2<Double>]

        init(_ event: PhysicalEvent, at point: CGPoint, in context: RuleContext) {
            start = event
            self.context = context
            points = [SIMD2(Double(point.x), Double(point.y))]
        }

        mutating func extend(to location: CGPoint?) {
            switch (location.map { SIMD2(Double($0.x), Double($0.y)) }, points.last) {
            case (let point?, let last?) where point != last && points.count > 1 && continues(through: last, to: point): points[points.endIndex - 1] = point
            case (let point?, let last) where point != last: points.append(point)
            case (_, _): return
            }
        }

        func stroke(at time: Duration, distance: Double) -> PhysicalEvent? {
            let moved = points.first.map { start in points.dropFirst().contains { simd_length_squared($0 - start) >= distance * distance } }
            return moved == true
                ? PhysicalEvent(trigger: .stroke(points), edge: .pulse, timestamp: time, device: start.device, modifiers: start.modifiers, location: start.location, instance: start.instance) : nil
        }

        private func continues(through last: SIMD2<Double>, to point: SIMD2<Double>) -> Bool {
            let incoming = last - points[points.endIndex - 2]
            let outgoing = point - last
            return simd_cross(incoming, outgoing).z == 0 && simd_dot(incoming, outgoing) > 0
        }
    }

    private struct Segment: Sendable {
        let start: Double
        let end: Double
        let point: SIMD2<Double>
        let direction: SIMD2<Double>

        func position(at distance: Double) -> SIMD2<Double> { point + direction * (distance - end) }

        func reversed(from origin: SIMD2<Double>) -> Self { Self(start: 1 - end, end: 1 - start, point: position(at: start) - origin, direction: -direction) }
    }

    private let length: Double
    private let segments: [Segment]

    init?(_ points: [SIMD2<Double>]) {
        let edges = points.adjacentPairs()
        let distances = edges.reductions((total: 0.0, length: 0.0)) { previous, edge in
            let delta = edge.1 - edge.0
            let length = hypot(delta.x, delta.y)
            return (previous.total + length, length)
        }
        switch (points.first, distances.last?.total) {
        case (let origin?, let total?) where total.isFinite && total > 0:
            length = total
            segments = zip(edges, distances.adjacentPairs()).compactMap { edge, interval in
                let start = interval.0.total / total
                let end = interval.1.total / total
                return start < end ? Segment(start: start, end: end, point: (edge.1 - origin) / total, direction: (edge.1 - edge.0) / interval.1.length) : nil
            }
        default: return nil
        }
    }

    func matches(_ sample: PointerPath, tolerance: Double) -> Bool {
        switch (segments.first, sample.segments.first, segments.last, sample.segments.last) {
        case (let first?, let start?, let last?, let closing?)
        where tolerance.isFinite && tolerance >= 0 && simd_dot(first.direction, start.direction) > 0 && simd_dot(last.direction, closing.direction) > 0:
            let rounding = Double(segments.count + sample.segments.count) * Double.ulpOfOne
            let limit = max(tolerance / length, rounding)
            let forward = compare(sample.segments)
            switch forward.error {
            case _ where forward.alignment <= rounding || forward.error > limit * limit: return false
            case ...max(rounding * rounding, simd_length_squared(last.point + closing.point)): return true
            default:
                let reversed = sample.segments.reversed().lazy.map { $0.reversed(from: closing.point) }
                return compare(reversed).error >= forward.error
            }
        default: return false
        }
    }

    private func compare(_ path: some Collection<Segment>) -> (error: Double, alignment: Double) {
        let first = (recorded: segments.startIndex, drawn: path.startIndex)
        let intervals = sequence(first: first) { pair in
            let recorded = segments[pair.recorded].end
            let drawn = path[pair.drawn].end
            let next = (recorded: recorded <= drawn ? segments.index(after: pair.recorded) : pair.recorded, drawn: drawn <= recorded ? path.index(after: pair.drawn) : pair.drawn)
            return next.recorded < segments.endIndex && next.drawn < path.endIndex ? next : nil
        }
        return intervals.reduce((error: 0.0, alignment: 0.0)) { result, pair in
            let recorded = segments[pair.recorded]
            let drawn = path[pair.drawn]
            let end = min(recorded.end, drawn.end)
            let extent = end - max(recorded.start, drawn.start)
            let error = simd_distance_squared(recorded.position(at: end), drawn.position(at: end))
            let forward = simd_dot(recorded.direction, drawn.direction)
            let lateral = abs(simd_cross(recorded.direction, drawn.direction).z)
            return (max(result.error, error), result.alignment + extent * (forward - lateral))
        }
    }
}
