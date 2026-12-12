public import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Value == CGRect {
    public func resizingCooperatively(
        _ anchor: Key, to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat = 6, minSize: CGSize = CGSize(width: 100, height: 100), minimumSizes: [Key: CGSize] = [:]
    ) -> Self {
        let resized = { (direction: DisplayDirection, minimum: CGFloat) -> Self in
            self[anchor].flatMap { original -> Self? in
                switch (original.isFiniteNonEmpty, proposed.isFiniteNonEmpty, bounds.isFiniteNonEmpty) {
                case (true, true, true):
                    return original.resizing(anchor, along: direction, among: self, to: proposed, in: bounds, tolerance: tolerance.isFinite ? Swift.max(0, tolerance) : 0) { id in
                        minimumSizes[id].map { size in direction.axis == .horizontal ? size.width : size.height } ?? minimum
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
    fileprivate func spanning(_ lower: CGFloat, _ upper: CGFloat) -> CGRect { CGRect(x: lower, y: minY, width: upper - lower, height: height) }

    fileprivate func resizing<Key>(
        _ anchor: Key, along direction: DisplayDirection, among frames: [Key: CGRect], to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat, minimum: (Key) -> CGFloat
    ) -> [Key: CGRect] {
        let (current, proposal, limits) = (facing(direction), proposed.facing(direction), bounds.facing(direction))
        let coincident = frames.filter { _, frame in frame == self }
        let neighbors = frames.filter { id, frame in coincident[id] == nil && frame.isFiniteNonEmpty && frame.overlap(self, across: direction).shared >= -tolerance }.mapValues { frame in
            let span = frame.facing(direction)
            return (frame: span, before: current.minX - span.maxX, after: span.minX - current.maxX)
        }
        let preceding = neighbors.filter { _, neighbor in abs(neighbor.before) <= min(tolerance, abs(neighbor.after)) }
        let following = neighbors.filter { _, neighbor in abs(neighbor.after) <= tolerance && abs(neighbor.after) < abs(neighbor.before) }
        let starts = preceding.reduce((lower: limits.minX, upper: limits.maxX)) { range, entry in
            let neighbor = entry.value
            return (max(range.lower, neighbor.frame.minX + min(max(0, minimum(entry.key)), neighbor.frame.width) + neighbor.before), min(range.upper, limits.maxX + neighbor.before))
        }
        let ends = following.reduce((lower: limits.minX, upper: limits.maxX)) { range, entry in
            let neighbor = entry.value
            return (max(range.lower, limits.minX - neighbor.after), min(range.upper, neighbor.frame.maxX - min(max(0, minimum(entry.key)), neighbor.frame.width) - neighbor.after))
        }
        let groupMinimum = coincident.keys.map(minimum).reduce(max(0, minimum(anchor)), max)
        let length = min(groupMinimum, ends.upper - starts.lower)
        let start = min(max(proposal.minX, starts.lower), starts.upper, ends.upper - length)
        let end = min(max(proposal.maxX, ends.lower, starts.lower + length), ends.upper)
        let span: (lower: CGFloat, upper: CGFloat) =
            switch (starts.lower <= min(starts.upper, ends.upper) && ends.lower <= ends.upper, abs(proposal.minX - current.minX) > abs(proposal.maxX - current.maxX)) {
            case (false, _): (current.minX, current.maxX)
            case (true, true): (min(start, end - length), end)
            case (true, false): (start, max(end, start + length))
            }
        let back = direction.outward.inverted()
        return preceding.mapValues { neighbor in neighbor.frame.spanning(neighbor.frame.minX, span.lower - neighbor.before).applying(back) }.merging(
            following.mapValues { neighbor in neighbor.frame.spanning(span.upper + neighbor.after, neighbor.frame.maxX).applying(back) }
        ) { $1 }.merging(coincident.mapValues { _ in current.spanning(span.lower, span.upper).applying(back) }) { $1 }
    }
}
