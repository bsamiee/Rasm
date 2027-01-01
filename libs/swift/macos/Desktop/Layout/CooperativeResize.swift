public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public struct CooperativeResize<Key: Hashable>: Equatable {
    private struct Member: Equatable, Sendable {
        let frame: CGRect
        let horizontal: SharedEdge?
        let vertical: SharedEdge?

        func moved(by x: Movement, _ y: Movement) -> CGRect {
            let dx = horizontal?.offsets(for: x) ?? .zero
            let dy = vertical?.offsets(for: y) ?? .zero
            return CGRect(x: frame.minX + dx.near, y: frame.minY + dy.near, width: frame.width + dx.change, height: frame.height + dy.change)
        }
    }

    private let original: CGRect
    private let members: [Key: Member]

    public var originalFrames: [Key: CGRect] { members.mapValues(\.frame) }

    public init(of anchor: Key, among frames: [Key: CGRect], tolerance: CGFloat) {
        let original = frames[anchor] ?? .null
        let distance = tolerance.isFinite ? max(0, tolerance) : 0
        self.original = original
        let attached = original.isFiniteNonEmpty
        let others = attached ? frames.filter { _, frame in frame.isFiniteNonEmpty && frame != original } : [:]
        let horizontal = SharedEdge.contacts(of: original, among: others, tolerance: distance)
        let vertical = SharedEdge.contacts(of: original.facing(.down), among: others.mapValues { $0.facing(.down) }, tolerance: distance)
        members = frames.compactMapKeyedValues { id, frame in
            switch (horizontal[id], vertical[id]) {
            case (nil, nil) where attached && frame == original: Member(frame: frame, horizontal: .both, vertical: .both)
            case (nil, nil): nil
            case (let x, let y): Member(frame: frame, horizontal: x, vertical: y)
            }
        }
    }

    public func frames(to proposed: CGRect, in bounds: CGRect, moving edges: Set<Direction>? = nil, limits: (Key) -> (minimum: CGSize, maximum: CGSize?)) -> [Key: CGRect] {
        switch (members.isEmpty, proposed.isFiniteNonEmpty, bounds.isFiniteNonEmpty) {
        case (false, true, true):
            let reach = members.reduce((x: Reach.free, y: Reach.free)) { reach, entry in
                let (member, frame) = (entry.value, entry.value.frame)
                let (minimum, maximum) = limits(entry.key)
                let x = reach.x.including(member.horizontal, length: frame.width, first: bounds.minX - frame.minX, last: bounds.maxX - frame.maxX, minimum: minimum.width, maximum: maximum?.width)
                let y = reach.y.including(member.vertical, length: frame.height, first: bounds.minY - frame.minY, last: bounds.maxY - frame.maxY, minimum: minimum.height, maximum: maximum?.height)
                return (x, y)
            }
            let x = reach.x.movement(from: original, to: proposed, along: .right, moving: edges)
            let y = reach.y.movement(from: original.facing(.down), to: proposed.facing(.down), along: .down, moving: edges)
            return x == .zero && y == .zero ? originalFrames : members.mapValues { $0.moved(by: x, y) }
        default: return originalFrames
        }
    }
}

private enum SharedEdge: Sendable {
    case preceding
    case following
    case near
    case far
    case both

    static func contacts<Key>(of current: CGRect, among frames: [Key: CGRect], tolerance: CGFloat) -> [Key: Self] {
        func touches(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            let overlap = lhs.verticalOverlap(with: rhs)
            return overlap.shared > min(tolerance, overlap.shorter / 2)
        }
        let opposing = frames.compactMapValues { frame -> Self? in
            let before = abs(current.minX - frame.maxX)
            let after = abs(current.maxX - frame.minX)
            let aligned = min(abs(current.minX - frame.minX), abs(current.maxX - frame.maxX))
            let distance = min(before, after)
            return distance <= tolerance && distance < aligned && current.verticalOverlap(with: frame).shared >= -tolerance ? (before < after ? .preceding : .following) : nil
        }
        switch opposing.count {
        case 0, frames.count: return opposing
        default:
            let preceding = opposing.compactMap { id, edge in edge == .preceding ? frames[id] : nil }
            let following = opposing.compactMap { id, edge in edge == .following ? frames[id] : nil }
            return frames.compactMapKeyedValues { id, frame in
                switch opposing[id] {
                case let edge?: return edge
                case nil:
                    let starts = abs(frame.minX - current.minX) <= tolerance && preceding.contains { touches($0, frame) }
                    let ends = abs(frame.maxX - current.maxX) <= tolerance && following.contains { touches($0, frame) }
                    return starts ? (ends ? .both : .near) : (ends ? .far : nil)
                }
            }
        }
    }

    func offsets(for movement: Movement) -> Movement {
        switch self {
        case .preceding: Movement(near: 0, far: movement.near)
        case .following: Movement(near: movement.far, far: 0)
        case .near: Movement(near: movement.near, far: 0)
        case .far: Movement(near: 0, far: movement.far)
        case .both: movement
        }
    }
}

private struct Movement: Equatable, Sendable {
    static let zero = Self(near: 0, far: 0)
    let near: CGFloat
    let far: CGFloat
    var change: CGFloat { far - near }
}

private struct Reach: Sendable {
    private struct Interval: Sendable {
        static let free = Self(lower: -.infinity, upper: .infinity, floor: -.infinity, ceiling: .infinity)
        let lower: CGFloat
        let upper: CGFloat
        let floor: CGFloat
        let ceiling: CGFloat

        func intersecting(_ lower: CGFloat, _ upper: CGFloat, floor: CGFloat = -.infinity, ceiling: CGFloat = .infinity) -> Self {
            Self(lower: max(self.lower, lower), upper: min(self.upper, upper), floor: max(self.floor, floor), ceiling: min(self.ceiling, ceiling))
        }

        var limited: Self { floor > ceiling ? self : intersecting(clamping(floor), clamping(ceiling)) }
        func clamping(_ value: CGFloat) -> CGFloat { min(max(value, lower), upper) }
    }

    static let free = Self(near: .free, far: .free, change: .free)
    private let near: Interval
    private let far: Interval
    private let change: Interval

    func including(_ edge: SharedEdge?, length: CGFloat, first: CGFloat, last: CGFloat, minimum: CGFloat, maximum: CGFloat?) -> Self {
        let size = SpanConstraint(min: Double(minimum), max: Double(maximum ?? .infinity))
        let least = CGFloat(size.min) - length
        let most = CGFloat(size.max) - length
        return switch edge {
        case .preceding: Self(near: near.intersecting(least, last, ceiling: most), far: far, change: change)
        case .following: Self(near: near, far: far.intersecting(first, -least, floor: -most), change: change)
        case .near: Self(near: near.intersecting(first, -least, floor: -most), far: far, change: change)
        case .far: Self(near: near, far: far.intersecting(least, last, ceiling: most), change: change)
        case .both: Self(near: near.intersecting(first, .infinity), far: far.intersecting(-.infinity, last), change: change.intersecting(least, most))
        case nil: self
        }
    }

    func movement(from original: CGRect, to proposed: CGRect, along direction: Direction, moving edges: Set<Direction>?) -> Movement {
        let start = proposed.minX - original.minX
        let end = proposed.maxX - original.maxX
        let pinsEnd = edges.map { $0.contains(direction.opposite) && !$0.contains(direction) } ?? (abs(start) > abs(end))
        let starts = near.intersecting(-.infinity, far.upper - change.lower)
        let ends = far.intersecting(near.lower + change.lower, .infinity)
        let first = pinsEnd ? starts.intersecting(-.infinity, ends.limited.upper - change.lower).limited : starts.limited
        let last = pinsEnd ? ends.limited : ends.intersecting(first.lower + change.lower, .infinity).limited
        let minimum = max(change.lower, last.lower - first.upper)
        let maximum = min(max(minimum, change.upper), last.upper - first.lower)
        switch edges {
        case _ where first.lower > first.upper || last.lower > last.upper || maximum <= -original.width || maximum < minimum: return .zero
        case nil where near.upper == .infinity && far.lower == -.infinity:
            let delta = min(max(proposed.width - original.width, minimum), maximum)
            let origin = min(max(start, first.lower), last.upper - delta)
            return Movement(near: origin, far: origin + delta)
        case _ where pinsEnd:
            let upper = last.intersecting(first.lower + minimum, first.upper + maximum).clamping(end)
            return Movement(near: first.intersecting(upper - maximum, upper - minimum).clamping(start), far: upper)
        default:
            let lower = first.intersecting(last.lower - maximum, last.upper - minimum).clamping(start)
            return Movement(near: lower, far: last.intersecting(lower + minimum, lower + maximum).clamping(end))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CooperativeResize: Sendable where Key: Sendable {}

extension Dictionary where Value == CGRect {
    public func resizingCooperatively(
        _ anchor: Key, to proposed: CGRect, in bounds: CGRect, tolerance: CGFloat = 6, minimumSize: (Key) -> CGSize = { _ in CGSize(width: 100, height: 100) },
        maximumSize: (Key) -> CGSize? = { _ in nil }, moving edges: Set<Direction>? = nil
    ) -> Self {
        let moved = CooperativeResize(of: anchor, among: self, tolerance: tolerance).frames(to: proposed, in: bounds, moving: edges) { id in (minimumSize(id), maximumSize(id)) }
        return moved.count == count ? moved : merging(moved) { _, adjusted in adjusted }
    }
}
