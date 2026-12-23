public import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Value == CGRect {
    public func resizingCooperatively(
        _ anchor: Key, to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat = 6, minSize: CGSize = CGSize(width: 100, height: 100), minimumSizes: [Key: CGSize] = [:],
        maximumSizes: [Key: CGSize] = [:], moving edges: Set<DisplayDirection>? = nil
    ) -> Self {
        let resized = { (direction: DisplayDirection, minimum: CGFloat) -> Self in
            self[anchor].flatMap { original -> Self? in
                switch (original.isFiniteNonEmpty, proposed.isFiniteNonEmpty, bounds.isFiniteNonEmpty) {
                case (true, true, true):
                    let length = direction.axis.lanes.length
                    let near = direction.opposite
                    let pinsEnd = edges.map { $0.contains(near) && !$0.contains(direction) }
                    return original.resizing(anchor, along: direction, among: self, to: proposed, in: bounds, tolerance: tolerance.isFinite ? Swift.max(0, tolerance) : 0, pinEnd: pinsEnd) { id in
                        let lower = minimumSizes[id]?[keyPath: length] ?? minimum
                        let upper = maximumSizes[id]?[keyPath: length] ?? .infinity
                        return AxisSolveRequest(min: Double(lower), max: Double(upper))
                    }
                case (_, _, _): return nil
                }
            } ?? [:]
        }
        return merging(resized(.right, minSize.width)) { original, x in CGRect(x: x.minX, y: original.minY, width: x.width, height: original.height) }.merging(resized(.down, minSize.height)) {
            current, y in CGRect(x: current.minX, y: y.minY, width: current.width, height: y.height)
        }
    }
}

extension CGRect {
    fileprivate func resizing<Key>(
        _ anchor: Key, along direction: DisplayDirection, among frames: [Key: CGRect], to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat, pinEnd: Bool?, sizing: (Key) -> AxisSolveRequest
    ) -> [Key: CGRect] {
        let (current, proposal, limits) = (facing(direction), proposed.facing(direction), bounds.facing(direction))
        let coincident = frames.filter { _, frame in frame == self }
        let neighbors = frames.filter { id, frame in
            let overlap = frame.overlap(self, across: direction)
            let cross = frame.facing(direction)
            let corner = min(abs(current.minY - cross.maxY), abs(cross.minY - current.maxY)) <= tolerance
            return coincident[id] == nil && frame.isFiniteNonEmpty && (corner || overlap.shared > min(tolerance, overlap.shorter / 2))
        }.mapValues { frame in
            let span = frame.facing(direction)
            return (frame: span, before: current.minX - span.maxX, after: span.minX - current.maxX)
        }
        let preceding = neighbors.filter { _, neighbor in abs(neighbor.before) <= min(tolerance, abs(neighbor.after)) }
        let following = neighbors.filter { _, neighbor in abs(neighbor.after) <= tolerance && abs(neighbor.after) < abs(neighbor.before) }
        let starts = preceding.reduce((lower: limits.minX, upper: limits.maxX)) { range, entry in
            let neighbor = entry.value
            let size = sizing(entry.key)
            let anchorOffset = neighbor.frame.minX + neighbor.before
            return (max(range.lower, anchorOffset + min(CGFloat(size.min), neighbor.frame.width)), min(range.upper, limits.maxX + neighbor.before, anchorOffset + CGFloat(size.max)))
        }
        let ends = following.reduce((lower: limits.minX, upper: limits.maxX)) { range, entry in
            let neighbor = entry.value
            let size = sizing(entry.key)
            let anchorOffset = neighbor.frame.maxX - neighbor.after
            return (max(range.lower, limits.minX - neighbor.after, anchorOffset - CGFloat(size.max)), min(range.upper, anchorOffset - min(CGFloat(size.min), neighbor.frame.width)))
        }
        let group = coincident.keys.map(sizing)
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
        return preceding.mapValues { neighbor in neighbor.frame.spanning(neighbor.frame.minX, span.lower - neighbor.before).applying(back) }.merging(
            following.mapValues { neighbor in neighbor.frame.spanning(span.upper + neighbor.after, neighbor.frame.maxX).applying(back) }
        ) { $1 }.merging(coincident.mapValues { _ in current.spanning(span.lower, span.upper).applying(back) }) { $1 }
    }

    fileprivate func spanning(_ lower: CGFloat, _ upper: CGFloat) -> CGRect { CGRect(x: lower, y: minY, width: upper - lower, height: height) }

    fileprivate func fittedSpan(origin: CGFloat, length: CGFloat, within bounds: CGRect) -> (lower: CGFloat, upper: CGFloat) {
        let start = min(max(origin, bounds.minX), bounds.maxX - length)
        return (start, start + length)
    }
}
