public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

private struct SharedEdges<Key: Hashable> {
    let direction: Direction
    let current: CGRect
    let members: [Key: (frame: CGRect, near: CGRectEdge?, far: CGRectEdge?)]

    init(of original: CGRect, along direction: Direction, among frames: [Key: CGRect], tolerance: CGFloat) {
        let (current, tolerance) = (original.facing(direction), max(0, tolerance))
        let others = frames.mapValues { frame in frame.facing(direction) }
        func touches(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            let overlap = lhs.verticalOverlap(with: rhs)
            return overlap.shared > min(tolerance, overlap.shorter / 2)
        }
        let neighbors = others.filter { _, other in min(abs(current.minY - other.maxY), abs(other.minY - current.maxY)) <= tolerance || touches(current, other) }
        let preceding = neighbors.filter { _, other in abs(current.minX - other.maxX) <= min(tolerance, abs(other.minX - current.maxX)) }
        let following = neighbors.filter { id, other in preceding[id] == nil && abs(other.minX - current.maxX) <= tolerance }
        (self.direction, self.current) = (direction, current)
        members = others.compactMapKeyedValues { id, frame -> (frame: CGRect, near: CGRectEdge?, far: CGRectEdge?)? in
            switch (preceding[id], following[id]) {
            case (.some, _): return (frame, nil, .minXEdge)
            case (nil, .some): return (frame, .maxXEdge, nil)
            case (nil, nil):
                let starts = abs(frame.minX - current.minX) <= tolerance && preceding.values.contains { before in touches(before, frame) }
                let ends = abs(frame.maxX - current.maxX) <= tolerance && following.values.contains { after in touches(after, frame) }
                return starts || ends ? (frame, starts ? .minXEdge : nil, ends ? .maxXEdge : nil) : nil
            }
        }
    }

    func spans(to proposed: CGRect, in bounds: CGRect, coincident: Set<Key>, pinningEnd pinsEnd: Bool?, sizing: (Key) -> (min: CGFloat, max: CGFloat)) -> [Key: (lower: CGFloat, upper: CGFloat)] {
        let (proposal, limits) = (proposed.facing(direction), bounds.facing(direction))
        func reach(of line: CGRectEdge, at position: CGFloat) -> (lower: CGFloat, upper: CGFloat) {
            members.reduce((lower: limits.minX, upper: limits.maxX)) { range, entry in
                let (frame, size) = (entry.value.frame, sizing(entry.key))
                let least = min(size.min, frame.width)
                let next: (lower: CGFloat, upper: CGFloat) =
                    switch (entry.value.near == line, entry.value.far == line) {
                    case (true, _): (max(limits.minX, frame.maxX - size.max) - (frame.minX - position), frame.maxX - least - (frame.minX - position))
                    case (false, true): (frame.minX + least - (frame.maxX - position), min(limits.maxX, frame.minX + size.max) - (frame.maxX - position))
                    case (false, false): range
                    }
                return (max(range.lower, next.lower), min(range.upper, next.upper))
            }
        }
        let (starts, ends) = (reach(of: .minXEdge, at: current.minX), reach(of: .maxXEdge, at: current.maxX))
        let group = coincident.union(members.lazy.filter { _, member in member.near == .minXEdge && member.far == .maxXEdge }.map(\.key)).map(sizing)
        let maximum = min(group.lazy.map(\.max).min() ?? .infinity, ends.upper - starts.lower)
        let minimum = min(max(1, group.lazy.map(\.min).max() ?? 0, ends.lower - starts.upper), maximum)
        let start = min(max(proposal.minX, starts.lower, ends.lower - maximum), starts.upper, ends.upper - minimum)
        let end = min(max(proposal.maxX, ends.lower, starts.lower + minimum), ends.upper, starts.upper + maximum)
        let length = min(max(proposal.width, minimum), maximum)
        let origin = min(max(proposal.minX, limits.minX), limits.maxX - length)
        let span: (lower: CGFloat, upper: CGFloat) =
            switch (
                starts.lower <= starts.upper && ends.lower <= ends.upper && maximum > 0 && maximum >= ends.lower - starts.upper, members.isEmpty && pinsEnd == nil,
                pinsEnd ?? (abs(proposal.minX - current.minX) > abs(proposal.maxX - current.maxX))
            ) {
            case (false, _, _): (current.minX, current.maxX)
            case (true, true, _): (origin, origin + length)
            case (true, false, true): (min(max(start, end - maximum), end - minimum), end)
            case (true, false, false): (start, min(max(end, start + minimum), start + maximum))
            }
        let shift = { (line: CGRectEdge?) -> CGFloat in line.map { line in line == .minXEdge ? span.lower - current.minX : span.upper - current.maxX } ?? 0 }
        let shared = members.mapValues { member in (lower: member.frame.minX + shift(member.near), upper: member.frame.maxX + shift(member.far)) }
        return shared.merging(coincident.map { id in (id, span) }) { _, group in group }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Value == CGRect {
    public func resizingCooperatively(
        _ anchor: Key, to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat = 6, minimumSize: (Key) -> CGSize = { _ in CGSize(width: 100, height: 100) },
        maximumSize: (Key) -> CGSize? = { _ in nil }, moving edges: Set<Direction>? = nil
    ) -> Self {
        let original = self[anchor] ?? .null
        let isResizable = [original, proposed, bounds].allSatisfy(\.isFiniteNonEmpty)
        let coincident = Set(lazy.filter { _, frame in isResizable && frame == original }.map(\.key))
        let others = filter { _, frame in isResizable && frame != original && frame.isFiniteNonEmpty }
        let (columns, rows) = (SharedEdges(of: original, along: .right, among: others, tolerance: tolerance), SharedEdges(of: original, along: .down, among: others, tolerance: tolerance))
        let sizes = [Key: (minimum: CGSize, maximum: CGSize?)](
            uniqueKeysWithValues: coincident.union(columns.members.keys).union(rows.members.keys).map { id in (id, (minimumSize(id), maximumSize(id))) })
        func spans(_ shared: SharedEdges<Key>) -> [Key: (lower: CGFloat, upper: CGFloat)] {
            let length = shared.direction.axis.length
            let pinsEnd = edges.map { edges in edges.contains(shared.direction.opposite) && !edges.contains(shared.direction) }
            return shared.spans(to: proposed, in: bounds, coincident: coincident, pinningEnd: pinsEnd) { id in
                let limits = SpanConstraint(min: Double(sizes[id]?.minimum[keyPath: length] ?? 0), max: Double(sizes[id]?.maximum?[keyPath: length] ?? .infinity))
                return (CGFloat(limits.min), CGFloat(limits.max))
            }
        }
        let (x, y) = (spans(columns), spans(rows))
        return mapKeyedValues { id, frame in frame.spanning(x[id], y[id]) }
    }
}

extension CGRect {
    fileprivate func spanning(_ x: (lower: CGFloat, upper: CGFloat)?, _ y: (lower: CGFloat, upper: CGFloat)?) -> CGRect {
        CGRect(x: x?.lower ?? minX, y: y?.lower ?? minY, width: x.map { span in span.upper - span.lower } ?? width, height: y.map { span in span.upper - span.lower } ?? height)
    }
}
