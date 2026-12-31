internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<Display> {
    private var usable: [Display] { filter(\.isUsable) }

    public subscript(id id: Display.ID) -> Display? { first { display in display.id == id } }

    public subscript(uuid uuid: UUID) -> Display? { first { display in display.uuid == uuid } }

    // --- [HOLDING]

    public func display(chosen id: Display.ID?, during session: LoginSession) -> Display? { session.locked ? first(where: \.isMain) : id.flatMap { id in self[id: id] } }

    public func display(at point: CGPoint, leaving previous: Display.ID? = nil, moving velocity: CGVector = .zero) -> Display? {
        let velocity = velocity.finiteOrZero
        return highest { display in
            let edges = Direction.allCases.filter { edge in (edge.axis == .horizontal ? point.x : point.y) == display.bounds[keyPath: edge.coordinate] }
            let departure = edges.reduce(0) { speed, edge in speed + velocity.dx * CGFloat(edge.step.dx) + velocity.dy * CGFloat(edge.step.dy) }
            return point.clamped(to: display.bounds) == point ? [edges.isEmpty ? 1 : 0, display.id == previous ? 1 : 0, departure, display.bounds.contains(point) ? 1 : 0] : nil
        }?.display
    }

    public func display(holding frame: CGRect, preferring preferred: Display.ID? = nil) -> Display? { holder(of: frame, preferring: preferred)?.display }

    public func home(of frame: CGRect, minimumShare: Double = 0.5) -> Display? {
        frame.isFiniteNonEmpty
            ? holder(of: frame).flatMap { holder in holder.rank[0] > frame.width * frame.height * minimumShare ? holder.display : nil } ?? first { display in display.isUsable && display.isMain }
                ?? usable.arranged(.rows, by: \.bounds).first : nil
    }

    private func holder(of frame: CGRect, preferring preferred: Display.ID? = nil) -> (display: Display, rank: [CGFloat])? {
        frame.isFiniteNonEmpty ? highest { display in frame.overlapArea(with: display.bounds).flatMap { area in area > 0 ? [area, display.id == preferred ? 1 : 0] : nil } } : nil
    }

    private func highest(_ rank: (Display) -> [CGFloat]?) -> (display: Display, rank: [CGFloat])? {
        usable.compactMap { display in rank(display).map { rank -> (display: Display, rank: [CGFloat]) in (display, rank + [display.isMain ? 1 : 0, -CGFloat(display.id.rawValue)]) } }.max {
            first, second in first.rank.lexicographicallyPrecedes(second.rank)
        }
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
            let forward = selector == .next
            return ring.firstIndex { $0.id == origin }.flatMap { index in ring.element(at: index + (forward ? 1 : -1)) ?? (wraps ? (forward ? ring.first : ring.last) : nil) }
        }
    }

    public func neighbor(of origin: Display.ID, toward direction: Direction, wraps: Bool = true, minimumAlignment: Double = 0.1) -> Display? {
        let usable = usable
        return usable[id: origin].flatMap { (origin: Display) -> Display? in
            let source = origin.bounds.facing(direction)
            return usable.lazy.compactMap { display -> (display: Display, rank: (Int, CGFloat, CGFloat, Display.ID))? in
                let frame = display.bounds.facing(direction)
                let overlap = display.bounds.overlap(origin.bounds, across: direction)
                let aligned = overlap.shared >= overlap.shorter * minimumAlignment
                let rise = abs(frame.midY - source.midY)
                return switch frame.midX - source.midX {
                case _ where display.id == origin.id: nil
                case let travel where travel > 0: (display, (aligned && frame.midX > source.maxX ? 0 : 1, hypot(travel, rise), 0, display.id))
                case _ where wraps: (display, (aligned ? 2 : 3, frame.midX, rise, display.id))
                default: nil
                }
            }.min { lhs, rhs in lhs.rank < rhs.rank }?.display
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
