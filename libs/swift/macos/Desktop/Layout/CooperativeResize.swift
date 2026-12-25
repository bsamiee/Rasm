public import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Value == CGRect {
    public func resizingCooperatively(
        _ anchor: Key, to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat = 6, minimumSize: (Key) -> CGSize = { _ in CGSize(width: 100, height: 100) },
        maximumSize: (Key) -> CGSize? = { _ in nil }, moving edges: Set<Direction>? = nil
    ) -> Self {
        func resized(_ direction: Direction) -> Self {
            let length = direction.axis.lanes.length
            let pinsEnd = edges.map { edges in edges.contains(direction.opposite) && !edges.contains(direction) }
            return self[anchor].flatMap { original -> Self? in
                [original, proposed, bounds].allSatisfy(\.isFiniteNonEmpty)
                    ? original.resizing(anchor, along: direction, among: self, to: proposed, in: bounds, tolerance: Swift.max(0, tolerance), pinEnd: pinsEnd) { id in
                        SpanConstraint(min: Double(minimumSize(id)[keyPath: length]), max: Double(maximumSize(id)?[keyPath: length] ?? .infinity))
                    } : nil
            } ?? [:]
        }
        return merging(resized(.right)) { original, x in CGRect(x: x.minX, y: original.minY, width: x.width, height: original.height) }.merging(resized(.down)) { current, y in
            CGRect(x: current.minX, y: y.minY, width: current.width, height: y.height)
        }
    }
}

extension CGRect {
    fileprivate func resizing<Key>(
        _ anchor: Key, along direction: Direction, among frames: [Key: CGRect], to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat, pinEnd: Bool?, sizing: (Key) -> SpanConstraint
    ) -> [Key: CGRect] {
        let (current, proposal, limits) = (facing(direction), proposed.facing(direction), bounds.facing(direction))
        let coincident = frames.filter { _, frame in frame == self }
        let others = frames.filter { id, frame in coincident[id] == nil && frame.isFiniteNonEmpty }.mapValues { frame in frame.facing(direction) }
        let touches = { (lhs: CGRect, rhs: CGRect) -> Bool in
            let shared = min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY)
            return shared > min(tolerance, min(lhs.height, rhs.height) / 2)
        }
        let neighbors = others.filter { _, other in
            let distance = min(abs(current.minY - other.maxY), abs(other.minY - current.maxY))
            return distance <= tolerance || touches(current, other)
        }.mapValues { other in (frame: other, before: abs(current.minX - other.maxX), after: abs(other.minX - current.maxX)) }
        let preceding = neighbors.filter { _, neighbor in neighbor.before <= min(tolerance, neighbor.after) }.mapValues(\.frame)
        let following = neighbors.filter { _, neighbor in neighbor.after <= tolerance && neighbor.after < neighbor.before }.mapValues(\.frame)
        let apart = others.filter { id, _ in preceding[id] == nil && following[id] == nil }
        let startingAlongside = apart.filter { _, other in abs(other.minX - current.minX) <= tolerance && preceding.values.contains { before in touches(before, other) } }
        let endingAlongside = apart.filter { _, other in abs(other.maxX - current.maxX) <= tolerance && following.values.contains { after in touches(after, other) } }
        func reach(of line: CGFloat, ending: [Key: CGRect], starting: [Key: CGRect]) -> (lower: CGFloat, upper: CGFloat) {
            let ends = ending.map { id, frame -> (lower: CGFloat, upper: CGFloat) in
                let size = sizing(id)
                let offset = frame.maxX - line
                let held = frame.minX - offset
                return (held + min(CGFloat(size.min), frame.width), min(limits.maxX - offset, held + CGFloat(size.max)))
            }
            let starts = starting.map { id, frame -> (lower: CGFloat, upper: CGFloat) in
                let size = sizing(id)
                let offset = frame.minX - line
                let held = frame.maxX - offset
                return (max(limits.minX - offset, held - CGFloat(size.max)), held - min(CGFloat(size.min), frame.width))
            }
            return (ends + starts).reduce((lower: limits.minX, upper: limits.maxX)) { range, next in (max(range.lower, next.lower), min(range.upper, next.upper)) }
        }
        let starts = reach(of: current.minX, ending: preceding, starting: startingAlongside)
        let ends = reach(of: current.maxX, ending: endingAlongside, starting: following)
        let spanning = startingAlongside.keys.filter { id in endingAlongside[id] != nil }
        let group = (Array(coincident.keys) + spanning).map(sizing)
        let maximum = min(CGFloat(group.map(\.max).min() ?? sizing(anchor).max), ends.upper - starts.lower)
        let minimum = min(max(1, CGFloat(group.map(\.min).max() ?? sizing(anchor).min), ends.lower - starts.upper), maximum)
        let start = min(max(proposal.minX, starts.lower, ends.lower - maximum), starts.upper, ends.upper - minimum)
        let end = min(max(proposal.maxX, ends.lower, starts.lower + minimum), ends.upper, starts.upper + maximum)
        let span: (lower: CGFloat, upper: CGFloat) =
            switch (
                starts.lower <= starts.upper && ends.lower <= ends.upper && maximum > 0 && maximum >= ends.lower - starts.upper, preceding.isEmpty && following.isEmpty,
                pinEnd ?? (abs(proposal.minX - current.minX) > abs(proposal.maxX - current.maxX))
            ) {
            case (false, _, _): (current.minX, current.maxX)
            case (true, true, _) where pinEnd == nil: fittedSpan(origin: proposal.minX, length: min(max(proposal.width, minimum), maximum), within: limits)
            case (true, _, true): (min(max(start, end - maximum), end - minimum), end)
            case (true, _, false): (start, min(max(end, start + minimum), start + maximum))
            }
        let back = direction.outward.inverted()
        let moved = others.compactMap { id, frame -> (Key, CGRect)? in
            let lower: CGFloat? = startingAlongside[id].map { _ in span.lower + frame.minX - current.minX } ?? following[id].map { _ in span.upper + frame.minX - current.maxX }
            let upper: CGFloat? = endingAlongside[id].map { _ in span.upper + frame.maxX - current.maxX } ?? preceding[id].map { _ in span.lower + frame.maxX - current.minX }
            return lower == nil && upper == nil ? nil : (id, frame.spanning(lower ?? frame.minX, upper ?? frame.maxX).applying(back))
        }
        return coincident.mapValues { _ in current.spanning(span.lower, span.upper).applying(back) }.merging(moved) { $1 }
    }

    fileprivate func spanning(_ lower: CGFloat, _ upper: CGFloat) -> CGRect { CGRect(x: lower, y: minY, width: upper - lower, height: height) }

    fileprivate func fittedSpan(origin: CGFloat, length: CGFloat, within bounds: CGRect) -> (lower: CGFloat, upper: CGFloat) {
        let start = min(max(origin, bounds.minX), bounds.maxX - length)
        return (start, start + length)
    }
}
