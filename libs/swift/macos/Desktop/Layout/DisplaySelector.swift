internal import Algorithms
public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum DisplayDirection: String, Hashable, Codable, Sendable, CaseIterable {
    case left
    case right
    case up
    case down

    public var step: (dx: Int, dy: Int) { traits.step }

    public var opposite: Self { traits.opposite }

    public var axis: LayoutAxis { step.dx == 0 ? .vertical : .horizontal }

    public var rectEdge: CGRectEdge { traits.rectEdge }

    var outward: CGAffineTransform { CGAffineTransform(a: CGFloat(step.dx), b: CGFloat(abs(step.dy)), c: CGFloat(step.dy), d: CGFloat(abs(step.dx)), tx: 0, ty: 0) }

    private var traits: (step: (dx: Int, dy: Int), opposite: Self, rectEdge: CGRectEdge) {
        switch self {
        case .left: ((-1, 0), .right, .minXEdge)
        case .right: ((1, 0), .left, .maxXEdge)
        case .up: ((0, -1), .down, .minYEdge)
        case .down: ((0, 1), .up, .maxYEdge)
        }
    }
}

@TaggedCodable public enum DisplaySelector: Hashable, Sendable {
    case next
    case previous
    case direction(direction: DisplayDirection)
    case index(slot: Int)

    public enum Order: String, Codable, Sendable {
        case rows
        case clockwise
    }

    public func destination(from origin: Display.ID, in displays: [Display], order: Order = .clockwise, wraps: Bool = true) -> Display? {
        let usable = displays.filter(\.isUsable)
        switch self {
        case .direction(let direction): return Display.directionalTarget(from: origin, direction: direction, in: usable, wrap: wraps)
        case .index(let slot): return slot > 0 && slot <= usable.count ? Display.zOrdered(usable, bounds: \.bounds)[slot - 1] : nil
        case .next, .previous:
            let ordered = order == .clockwise && usable.count > 2 ? Display.clockwise(usable, bounds: \.bounds) : Display.zOrdered(usable, bounds: \.bounds)
            return ordered.firstIndex { display in display.id == origin }.flatMap { index in
                let next = index + (self == .next ? 1 : -1)
                return ordered.indices.contains(next) ? ordered[next] : wraps ? (self == .next ? ordered.first : ordered.last) : nil
            }
        }
    }
}

public enum DisplayOverlap: Equatable, Sendable {
    case inside
    case contains
    case partial(area: Double)
    case disjoint
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {

    // --- [ORDERING]

    public static func clockwise<Item: Identifiable>(_ items: [Item], bounds: (Item) -> CGRect) -> [Item] where Item.ID: Comparable {
        let sides: [(side: DisplayDirection, walk: DisplayDirection)] = [(.up, .right), (.right, .down), (.down, .left), (.left, .up)]
        let shells = sequence(state: items.map { item in (item: item, bounds: bounds(item)) }) { remaining -> [(item: Item, bounds: CGRect)]? in
            let shell: [(item: Item, bounds: CGRect)] = sides.flatMap { side, walk in
                remaining.filter { entry in
                    !remaining.contains { other in
                        other.item.id != entry.item.id && other.bounds.facing(side).minX >= entry.bounds.facing(side).maxX && other.bounds.overlap(entry.bounds, across: side).shared > 0
                    }
                }.sorted { lhs, rhs in
                    (lhs.bounds.facing(walk).minX, lhs.bounds.facing(side.opposite).minX, lhs.item.id) < (rhs.bounds.facing(walk).minX, rhs.bounds.facing(side.opposite).minX, rhs.item.id)
                }
            }.uniqued { entry in entry.item.id }
            remaining.removeAll { entry in shell.contains { held in held.item.id == entry.item.id } }
            return shell.isEmpty ? nil : shell
        }
        return shells.joined().map(\.item)
    }

    public static func zOrdered<Item: Identifiable>(_ items: [Item], bounds: (Item) -> CGRect) -> [Item] where Item.ID: Comparable {
        let fromTop = items.map { item in (item: item, bounds: bounds(item)) }.sorted { lhs, rhs in (lhs.bounds.minY, lhs.bounds.minX, lhs.item.id) < (rhs.bounds.minY, rhs.bounds.minX, rhs.item.id) }
        let rows = fromTop.dropFirst().reductions((row: 0, bottom: fromTop.first?.bounds.maxY ?? 0)) {
            (row: (row: Int, bottom: CGFloat), next: (item: Item, bounds: CGRect)) -> (row: Int, bottom: CGFloat) in
            next.bounds.minY < row.bottom ? (row.row, min(row.bottom, next.bounds.maxY)) : (row.row + 1, next.bounds.maxY)
        }
        return zip(rows, fromTop).sorted { lhs, rhs in (lhs.0.row, lhs.1.bounds.minX, lhs.1.bounds.minY, lhs.1.item.id) < (rhs.0.row, rhs.1.bounds.minX, rhs.1.bounds.minY, rhs.1.item.id) }.map(
            \.1.item)
    }

    // --- [TARGETING]

    public static func containing(_ point: CGPoint, in displays: some Sequence<Self>, previous: ID? = nil, velocity: CGVector = .zero) -> Self? {
        let dx = velocity.dx.isFinite ? velocity.dx : 0
        let dy = velocity.dy.isFinite ? velocity.dy : 0
        func preference(_ display: Self) -> (Int, Int, CGFloat, Int, Int, UInt32) {
            let bounds = display.bounds
            let onVerticalEdge = point.x == bounds.minX || point.x == bounds.maxX
            let onHorizontalEdge = point.y == bounds.minY || point.y == bounds.maxY
            let departureX = onVerticalEdge ? (point.x == bounds.maxX ? dx : -dx) : 0
            let departureY = onHorizontalEdge ? (point.y == bounds.maxY ? dy : -dy) : 0
            return (
                onVerticalEdge || onHorizontalEdge ? 0 : 1, display.id == previous ? 1 : 0, departureX + departureY, bounds.contains(point) ? 1 : 0, display.isMain ? 1 : 0,
                UInt32.max - display.id.rawValue
            )
        }
        return displays.lazy.filter { display in
            let bounds = display.bounds
            return display.isUsable && point.x >= bounds.minX && point.x <= bounds.maxX && point.y >= bounds.minY && point.y <= bounds.maxY
        }.max { first, second in preference(first) < preference(second) }
    }

    public static func directionalTarget(from originID: ID, direction: DisplayDirection, in displays: [Self], wrap: Bool = true, spanOverlapRatio: Double = 0.1) -> Self? {
        let usable = displays.filter(\.isUsable)
        return usable.first { display in display.id == originID }.flatMap { (origin: Self) -> Self? in
            let others = usable.filter { display in display.id != originID }
            let source = origin.bounds.facing(direction)
            let ahead = others.filter { display in display.bounds.facing(direction).midX > source.midX }
            func aligned(_ display: Self) -> Bool {
                let overlap = display.bounds.overlap(origin.bounds, across: direction)
                return overlap.shared >= overlap.shorter * spanOverlapRatio
            }
            func wrappedRank(_ display: Self) -> (Int, CGFloat, CGFloat, ID) {
                let frame = display.bounds.facing(direction)
                return (aligned(display) ? 0 : 1, frame.midX, abs(frame.midY - source.midY), display.id)
            }
            let direct = ahead.filter { display in display.bounds.facing(direction).midX > source.maxX && aligned(display) }
            return nearest(to: origin.bounds, in: direct) ?? nearest(to: origin.bounds, in: ahead) ?? (wrap ? others.min { lhs, rhs in wrappedRank(lhs) < wrappedRank(rhs) } : nil)
        }
    }

    public static func outerEdgeDisplay(for edge: DisplayDirection, in displays: [Self], from originID: ID? = nil, overlapThreshold: Double? = nil) -> Self? {
        let usable = displays.filter(\.isUsable)
        let outward = { (display: Self) -> Self? in
            nearest(
                to: display.bounds,
                in: usable.filter { other in
                    let overlap = other.bounds.overlap(display.bounds, across: edge)
                    return other.bounds.facing(edge).midX > display.bounds.facing(edge).maxX && max(0, overlap.shared) >= (overlapThreshold ?? min(100, overlap.shorter / 2))
                })
        }
        return switch originID {
        case let id?: usable.first { display in display.id == id }.map { origin in sequence(first: origin, next: outward).reduce(origin) { _, next in next } }
        case nil: zOrdered(usable, bounds: \.bounds).first { display in outward(display) == nil }
        }
    }

    public static func stackTarget(for frame: CGRect, in displays: [Self], minimumOverlapFraction: Double = 0.5) -> Self? {
        let usable = zOrdered(displays.filter(\.isUsable), bounds: \.bounds)
        let held: [(display: Self, area: Double)] = usable.compactMap { display in frame.overlapArea(with: display.bounds).map { area in (display: display, area: area) } }
        let frameArea = Double(frame.width * frame.height)
        let majority = held.filter { entry in entry.area > frameArea * minimumOverlapFraction }.max { lhs, rhs in (lhs.area, lhs.display.isMain ? 1 : 0) < (rhs.area, rhs.display.isMain ? 1 : 0) }
        return frameArea > 0 ? majority?.display ?? usable.first(where: \.isMain) ?? usable.first : greatestOverlap(for: frame, in: usable)
    }

    public static func greatestOverlap(for frame: CGRect, in displays: [Self], preferring preferred: ID? = nil) -> Self? {
        let held: [(display: Self, area: Double)] = (frame.isFiniteNonEmpty ? displays : []).filter(\.isUsable).compactMap { display in
            frame.overlapArea(with: display.bounds).flatMap { area in area > 0 ? (display: display, area: area) : nil }
        }
        let rank = { (display: Self, area: Double) in (area, display.id == preferred ? 1 : 0, display.isMain ? 1 : 0, UInt32.max - display.id.rawValue) }
        return held.max { lhs, rhs in rank(lhs.display, lhs.area) < rank(rhs.display, rhs.area) }?.display
    }

    private static func nearest(to origin: CGRect, in displays: [Self]) -> Self? {
        let rank = { (display: Self) in (hypot(display.bounds.midX - origin.midX, display.bounds.midY - origin.midY), display.id) }
        return displays.min { lhs, rhs in rank(lhs) < rank(rhs) }
    }
}
