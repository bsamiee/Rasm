internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "action") public enum DisplaySelector: Hashable, Sendable {
    public enum Order: String, Codable, Sendable {
        case rows
        case clockwise
    }

    case next
    case previous
    case direction(direction: Direction)
    case index(slot: Int)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<Display> {
    private var usable: LazyFilterSequence<Self> { lazy.filter(\.isUsable) }

    public subscript(id id: Display.ID) -> Display? { first { display in display.id == id } }
    public subscript(uuid uuid: UUID) -> Display? { first { display in display.uuid == uuid } }

    // --- [HOLDING] ---------------------------------------------------------------------

    public func display(chosen id: Display.ID?, during session: LoginSession) -> Display? { session.locked ? first(where: \.isMain) : id.flatMap { id in self[id: id] } }

    public func display(at point: CGPoint, leaving previous: Display.ID? = nil, moving velocity: CGVector = .zero) -> Display? {
        let velocity = velocity.finiteOrZero
        func ranked(_ display: Display) -> (display: Display, rank: (Int, Int, CGFloat, Int, Int, Display.ID)) {
            let bounds = display.bounds
            let x: CGFloat = point.x == bounds.minX ? 1 : point.x == bounds.maxX ? -1 : 0
            let y: CGFloat = point.y == bounds.minY ? 1 : point.y == bounds.maxY ? -1 : 0
            let arrival = velocity.dx * x + velocity.dy * y
            let boundary = x == 0 && y == 0 ? 0 : 1
            let changed = display.id == previous ? 0 : 1
            return (display, (boundary, changed, arrival, bounds.contains(point) ? 0 : 1, display.isMain ? 0 : 1, display.id))
        }
        let candidates = usable.filter { point.clamped(to: $0.bounds) == point }
        return candidates.map(ranked).min { lhs, rhs in lhs.rank < rhs.rank }?.display
    }

    public func display(holding frame: CGRect, preferring preferred: Display.ID? = nil) -> Display? { frame.isFiniteNonEmpty ? holder(of: frame, preferring: preferred, minimumShare: 0) : nil }

    public func home(of frame: CGRect, minimumShare: Double = 0.5) -> Display? {
        frame.isFiniteNonEmpty ? holder(of: frame, preferring: nil, minimumShare: minimumShare) ?? usable.first(where: \.isMain) ?? usable.arranged(.rows, by: \.bounds).first : nil
    }

    private func holder(of frame: CGRect, preferring preferred: Display.ID?, minimumShare: Double) -> Display? {
        usable.compactMap { display -> (display: Display, rank: (Int, CGFloat, Int, Int, Display.ID))? in
            let overlap = frame.intersection(display.bounds)
            let area = overlap.areaMagnitude
            let qualifies = minimumShare <= 0 || (overlap.width / frame.width) * (overlap.height / frame.height) > minimumShare
            let changed = display.id == preferred ? 0 : 1
            let secondary = display.isMain ? 0 : 1
            return area.significand > 0 && qualifies ? (display, (-area.exponent, -area.significand, changed, secondary, display.id)) : nil
        }.min { lhs, rhs in lhs.rank < rhs.rank }?.display
    }

    // --- [STEPPING] --------------------------------------------------------------------

    public func display(_ selector: DisplaySelector, from origin: Display.ID, order: DisplaySelector.Order = .clockwise, wraps: Bool = true, minimumAlignment: Double? = nil) -> Display? {
        switch selector {
        case .direction(let direction): return neighbor(of: origin, toward: direction, wraps: wraps, minimumAlignment: minimumAlignment)
        case .index(let slot) where slot > 0: return usable.arranged(.rows, by: \.bounds).element(at: slot - 1)
        case .index: return nil
        case .next, .previous:
            let ring = usable.arranged(order == .clockwise && !usable.dropFirst(2).isEmpty ? .clockwise : .rows, by: \.bounds)
            let forward = selector == .next
            return ring.firstIndex { $0.id == origin }.flatMap { index in ring.element(at: index + (forward ? 1 : -1)) ?? (wraps ? (forward ? ring.first : ring.last) : nil) }
        }
    }

    public func neighbor(of origin: Display.ID, toward direction: Direction, wraps: Bool = true, minimumAlignment: Double? = nil) -> Display? {
        let usable = usable
        return usable[id: origin].flatMap { (origin: Display) -> Display? in
            let source = origin.bounds.facing(direction)
            return usable.lazy.compactMap { display -> (display: Display, rank: (Int, CGFloat, CGFloat, Display.ID))? in
                let frame = display.bounds.facing(direction)
                let overlap = frame.verticalOverlap(with: source)
                let aligned = overlap.shared >= overlap.shorter * (minimumAlignment ?? 0.1)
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
            let source = display.bounds.facing(edge)
            return usable.compactMap { other -> (display: Display, distance: CGFloat)? in
                let frame = other.bounds.facing(edge)
                let overlap = frame.verticalOverlap(with: source)
                let aligned = Swift.max(0, overlap.shared) >= (minimumOverlap ?? Swift.min(100, overlap.shorter / 2))
                return frame.midX > source.maxX && aligned ? (other, hypot(frame.midX - source.midX, frame.midY - source.midY)) : nil
            }.min { lhs, rhs in (lhs.distance, lhs.display.id) < (rhs.distance, rhs.display.id) }?.display
        }
        return switch origin {
        case let id?: usable[id: id].map { origin in sequence(first: origin, next: outward).reduce(origin) { _, next in next } }
        case nil: usable.arranged(.rows, by: \.bounds).first { display in outward(display) == nil }
        }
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
                let projected = remaining.map { entry in (entry: entry, frame: entry.frame.facing(side), start: entry.frame.facing(walk).minX) }
                return projected.filter { candidate in
                    !projected.contains { other in
                        other.entry.item.id != candidate.entry.item.id && other.frame.minX >= candidate.frame.maxX && other.frame.verticalOverlap(with: candidate.frame).shared > 0
                    }
                }.sorted { lhs, rhs in (lhs.start, -lhs.frame.maxX, lhs.entry.item.id) < (rhs.start, -rhs.frame.maxX, rhs.entry.item.id) }.map(\.entry)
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
