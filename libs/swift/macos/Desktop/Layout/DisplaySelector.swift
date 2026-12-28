internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum Direction: String, Hashable, Codable, Sendable, CaseIterable {
    case left
    case right
    case up
    case down

    public var step: (dx: Int, dy: Int) { traits.step }

    public var opposite: Self { traits.opposite }

    public var axis: LayoutAxis { step.dx == 0 ? .vertical : .horizontal }

    public var rectEdge: CGRectEdge { traits.rectEdge }

    var coordinate: KeyPath<CGRect, CGFloat> { traits.coordinate }

    var outward: CGAffineTransform {
        let (x, y) = step
        return CGAffineTransform(a: CGFloat(x), b: CGFloat(abs(y)), c: CGFloat(y), d: CGFloat(abs(x)), tx: 0, ty: 0)
    }

    package func displacement(_ distance: Double) -> CGVector { CGVector(dx: Double(step.dx) * distance, dy: Double(step.dy) * distance) }

    private var traits: (step: (dx: Int, dy: Int), opposite: Self, rectEdge: CGRectEdge, coordinate: KeyPath<CGRect, CGFloat>) {
        switch self {
        case .left: ((-1, 0), .right, .minXEdge, \.minX)
        case .right: ((1, 0), .left, .maxXEdge, \.maxX)
        case .up: ((0, -1), .down, .minYEdge, \.minY)
        case .down: ((0, 1), .up, .maxYEdge, \.maxY)
        }
    }
}

@TaggedCodable(tag: "action") public enum DisplaySelector: Hashable, Sendable {
    case next
    case previous
    case direction(direction: Direction)
    case index(slot: Int)

    public enum Order: String, Codable, Sendable {
        case rows
        case clockwise
    }
}

public enum DisplayOverlap: Equatable, Sendable {
    case inside
    case contains
    case partial(area: Double)
    case disjoint
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<Display> {
    private var usable: [Display] { filter(\.isUsable) }

    public subscript(id id: Display.ID) -> Display? { first { display in display.id == id } }

    public subscript(uuid uuid: UUID) -> Display? { first { display in display.uuid == uuid } }

    // --- [HOLDING]

    public func display(chosen id: Display.ID?, during session: LoginSession) -> Display? { session.locked ? first(where: \.isMain) : id.flatMap { id in self[id: id] } }

    public func display(at point: CGPoint, leaving previous: Display.ID? = nil, moving velocity: CGVector = .zero) -> Display? {
        let velocity = velocity.finiteOrZero
        func preference(_ display: Display) -> (Int, Int, CGFloat, Int, Int, UInt32) {
            let bounds = display.bounds
            let onVerticalEdge = point.x == bounds.minX || point.x == bounds.maxX
            let onHorizontalEdge = point.y == bounds.minY || point.y == bounds.maxY
            let departureX = onVerticalEdge ? (point.x == bounds.maxX ? velocity.dx : -velocity.dx) : 0
            let departureY = onHorizontalEdge ? (point.y == bounds.maxY ? velocity.dy : -velocity.dy) : 0
            return (
                onVerticalEdge || onHorizontalEdge ? 0 : 1, display.id == previous ? 1 : 0, departureX + departureY, bounds.contains(point) ? 1 : 0, display.isMain ? 1 : 0,
                UInt32.max - display.id.rawValue
            )
        }
        return usable.filter { display in point.clamped(to: display.bounds) == point }.max { first, second in preference(first) < preference(second) }
    }

    public func display(holding frame: CGRect, preferring preferred: Display.ID? = nil) -> Display? {
        let held: [(display: Display, area: Double)] = (frame.isFiniteNonEmpty ? usable : []).compactMap { display in
            frame.overlapArea(with: display.bounds).flatMap { area in area > 0 ? (display: display, area: area) : nil }
        }
        let rank = { (display: Display, area: Double) in (area, display.id == preferred ? 1 : 0, display.isMain ? 1 : 0, UInt32.max - display.id.rawValue) }
        return held.max { lhs, rhs in rank(lhs.display, lhs.area) < rank(rhs.display, rhs.area) }?.display
    }

    public func home(of frame: CGRect, minimumShare: Double = 0.5) -> Display? {
        let area = Double(frame.width * frame.height)
        let holder = display(holding: frame).flatMap { display in (frame.overlapArea(with: display.bounds) ?? 0) > area * minimumShare ? display : nil }
        let ordered = usable.arranged(.rows, by: \.bounds)
        return area > 0 ? holder ?? ordered.first(where: \.isMain) ?? ordered.first : nil
    }

    // --- [STEPPING]

    public func display(_ selector: DisplaySelector, from origin: Display.ID, order: DisplaySelector.Order = .clockwise, wraps: Bool = true) -> Display? {
        switch selector {
        case .direction(let direction): return neighbor(of: origin, toward: direction, wraps: wraps)
        case .index(let slot) where slot > 0: return usable.arranged(.rows, by: \.bounds).element(at: slot - 1)
        case .index: return nil
        case .next, .previous:
            let usable = usable
            let ring = usable.arranged(usable.count > 2 ? order : .rows, by: \.bounds)
            let ordered = selector == .next ? ring : ring.reversed()
            return ordered.firstIndex { display in display.id == origin }.flatMap { index in ordered.dropFirst(index + 1).first ?? (wraps ? ordered.first : nil) }
        }
    }

    public func neighbor(of origin: Display.ID, toward direction: Direction, wraps: Bool = true, minimumAlignment: Double = 0.1) -> Display? {
        let usable = usable
        return usable[id: origin].flatMap { (origin: Display) -> Display? in
            let others = usable.filter { display in display.id != origin.id }
            let source = origin.bounds.facing(direction)
            let ahead = others.filter { display in display.bounds.facing(direction).midX > source.midX }
            func isAligned(_ display: Display) -> Bool {
                let overlap = display.bounds.overlap(origin.bounds, across: direction)
                return overlap.shared >= overlap.shorter * minimumAlignment
            }
            func wrappedRank(_ display: Display) -> (Int, CGFloat, CGFloat, Display.ID) {
                let frame = display.bounds.facing(direction)
                return (isAligned(display) ? 0 : 1, frame.midX, abs(frame.midY - source.midY), display.id)
            }
            let direct = ahead.filter { display in display.bounds.facing(direction).midX > source.maxX && isAligned(display) }
            return direct.nearest(to: origin.bounds) ?? ahead.nearest(to: origin.bounds) ?? (wraps ? others.min { lhs, rhs in wrappedRank(lhs) < wrappedRank(rhs) } : nil)
        }
    }

    public func outermost(toward edge: Direction, from origin: Display.ID? = nil, minimumOverlap: Double? = nil) -> Display? {
        let usable = usable
        let outward = { (display: Display) -> Display? in
            usable.filter { other in
                let overlap = other.bounds.overlap(display.bounds, across: edge)
                return other.bounds.facing(edge).midX > display.bounds.facing(edge).maxX && Swift.max(0, overlap.shared) >= (minimumOverlap ?? Swift.min(100, overlap.shorter / 2))
            }.nearest(to: display.bounds)
        }
        return switch origin {
        case let id?: usable[id: id].map { origin in sequence(first: origin, next: outward).reduce(origin) { _, next in next } }
        case nil: usable.arranged(.rows, by: \.bounds).first { display in outward(display) == nil }
        }
    }

    private func nearest(to origin: CGRect) -> Display? {
        let rank = { (display: Display) in (hypot(display.bounds.midX - origin.midX, display.bounds.midY - origin.midY), display.id) }
        return self.min { lhs, rhs in rank(lhs) < rank(rhs) }
    }
}

extension Sequence where Element: Identifiable, Element.ID: Comparable {
    public func arranged(_ order: DisplaySelector.Order, by frame: (Element) -> CGRect) -> [Element] {
        let framed = map { item in (item: item, frame: frame(item)) }
        return switch order {
        case .rows: Self.rows(framed)
        case .clockwise: Self.clockwise(framed)
        }
    }

    private static func clockwise(_ items: [(item: Element, frame: CGRect)]) -> [Element] {
        let sides: [(side: Direction, walk: Direction)] = [(.up, .right), (.right, .down), (.down, .left), (.left, .up)]
        let shells = sequence(state: items) { remaining -> [(item: Element, frame: CGRect)]? in
            let shell: [(item: Element, frame: CGRect)] = sides.flatMap { side, walk in
                remaining.filter { entry in
                    !remaining.contains { other in
                        other.item.id != entry.item.id && other.frame.facing(side).minX >= entry.frame.facing(side).maxX && other.frame.overlap(entry.frame, across: side).shared > 0
                    }
                }.sorted { lhs, rhs in
                    (lhs.frame.facing(walk).minX, lhs.frame.facing(side.opposite).minX, lhs.item.id) < (rhs.frame.facing(walk).minX, rhs.frame.facing(side.opposite).minX, rhs.item.id)
                }
            }.uniqued { entry in entry.item.id }
            let ids = Set(shell.lazy.map(\.item.id))
            remaining.removeAll { entry in ids.contains(entry.item.id) }
            return shell.isEmpty ? nil : shell
        }
        return shells.joined().map(\.item)
    }

    private static func rows(_ items: [(item: Element, frame: CGRect)]) -> [Element] {
        let fromTop = items.sorted { lhs, rhs in (lhs.frame.minY, lhs.frame.minX, lhs.item.id) < (rhs.frame.minY, rhs.frame.minX, rhs.item.id) }
        let rows = fromTop.dropFirst().reductions((row: 0, bottom: fromTop.first?.frame.maxY ?? 0)) {
            (row: (row: Int, bottom: CGFloat), next: (item: Element, frame: CGRect)) -> (row: Int, bottom: CGFloat) in
            next.frame.minY < row.bottom ? (row.row, Swift.min(row.bottom, next.frame.maxY)) : (row.row + 1, next.frame.maxY)
        }
        return zip(rows, fromTop).sorted { lhs, rhs in (lhs.0.row, lhs.1.frame.minX, lhs.1.frame.minY, lhs.1.item.id) < (rhs.0.row, rhs.1.frame.minX, rhs.1.frame.minY, rhs.1.item.id) }.map(\.1.item)
    }
}
