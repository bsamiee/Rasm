internal import Algorithms
public import AppKit
public import CoreGraphics
internal import Encoding
public import Foundation
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "action") public enum DisplaySelector: Hashable, Sendable {
    public enum Order: Hashable, Codable, Sendable {
        case rows
        case clockwise
        case grid(primary: Direction, secondary: Direction)
        case counterclockwise
    }

    case next
    case previous
    case direction(direction: Direction)
    case index(slot: Int)
}

public enum DisplayChoice: RawRepresentable, Hashable, Codable, Sendable {
    case notched
    case focused
    case menuBar
    case id(UUID)

    public init?(rawValue: String) {
        switch [Self.notched, .focused, .menuBar].first(where: { $0.rawValue == rawValue }) ?? UUID(uuidString: rawValue).map(Self.id) {
        case let choice?: self = choice
        case nil: return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .notched: "notched"
        case .focused: "focused"
        case .menuBar: "menuBar"
        case .id(let id): id.uuidString
        }
    }

    @MainActor public func screen(orElse fallback: NSScreen? = nil) -> NSScreen? {
        let screens = NSScreen.screens
        let chosen: NSScreen? =
            switch self {
            case .notched: screens.first { screen in screen.safeAreaInsets.top > 0 }
            case .focused: .main
            case .menuBar: screens.first
            case .id(let id): screens.first { screen in screen.displayID?.uuid == id }
            }
        return chosen ?? fallback
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<Display> {
    private var usable: LazyFilterSequence<Self> { lazy.filter(\.isUsable) }

    public subscript(id id: Display.ID) -> Display? { first { display in display.id == id } }
    public subscript(uuid uuid: UUID) -> Display? { first { display in display.uuid == uuid } }

    // --- [HOLDING]

    public func display(chosen id: Display.ID?, during session: LoginSession, whenLocked: (Display) -> Bool = { $0.isMain }) -> Display? {
        session.locked ? first(where: whenLocked) : id.flatMap { id in self[id: id] }
    }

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

    // --- [STEPPING]

    public func display(_ selector: DisplaySelector, from origin: Display.ID, order: DisplaySelector.Order = .clockwise, wraps: Bool = true, minimumAlignment: Double? = nil) -> Display? {
        switch selector {
        case .direction(let direction): return neighbor(of: origin, toward: direction, wraps: wraps, minimumAlignment: minimumAlignment)
        case .index(let slot): return usable.arranged(order, by: \.bounds).element(at: slot &- 1)
        case .next, .previous:
            let ring = usable.arranged(order, by: \.bounds)
            let step = selector == .next ? 1 : -1
            return ring.firstIndex { $0.id == origin }.flatMap { index in
                let destination = index + step
                return ring.element(at: wraps ? (destination + ring.count) % ring.count : destination)
            }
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
                let travel = frame.midX - source.midX
                let rank: (Int, CGFloat, CGFloat, Display.ID) =
                    travel > 0 ? (aligned && frame.midX > source.maxX ? 0 : 1, hypot(travel, rise), 0, display.id) : (aligned ? 2 : 3, frame.midX, rise, display.id)
                return display.id != origin.id && (travel > 0 || wraps) ? (display, rank) : nil
            }.min { lhs, rhs in lhs.rank < rhs.rank }?.display
        }
    }

    public func outermost(toward edge: Direction, from origin: Display.ID? = nil, minimumOverlap: Double? = nil, minimumFraction: CGFloat = 0.5) -> Display? {
        let usable = usable
        let outward = { (display: Display) -> Display? in
            let source = display.bounds.facing(edge)
            return usable.compactMap { other -> (display: Display, distance: CGFloat)? in
                let frame = other.bounds.facing(edge)
                let overlap = frame.verticalOverlap(with: source)
                let aligned = Swift.max(0, overlap.shared) >= (minimumOverlap ?? overlap.shorter * minimumFraction)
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
        case .counterclockwise: Array(Self.clockwise(framed).reversed())
        case .grid(let primary, let secondary):
            Self.rows(
                framed.map { item, frame in
                    let row = frame.facing(primary)
                    let cross = secondary.sign > 0 ? row.minY : -row.maxY
                    return (item, CGRect(x: row.minX, y: cross, width: row.width, height: row.height))
                })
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

extension Collection<NSScreen> {
    @MainActor public func screen(at point: CGPoint) -> NSScreen? { first { screen in screen.frame.contains(point) } }

    @MainActor public func screen(holding rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return lazy.compactMap { screen -> (screen: NSScreen, rank: (Int, CGFloat, Int))? in
            let frame = screen.frame
            let area = frame.intersection(rect).areaMagnitude
            let centered = frame.contains(center)
            return area.significand > 0 || centered ? (screen, (area.exponent, area.significand, centered ? 1 : 0)) : nil
        }.max { lhs, rhs in lhs.rank < rhs.rank }?.screen
    }

    @MainActor public func screen(matching id: CGDirectDisplayID?, orElse fallback: NSScreen? = nil) -> NSScreen? {
        func current(_ previous: NSScreen) -> NSScreen? {
            let previousID = previous.cgDirectDisplayID
            return first { screen in screen === previous || (previousID != nil && screen.cgDirectDisplayID == previousID) }
        }
        return id.flatMap { id in first { screen in screen.cgDirectDisplayID == id } } ?? fallback.flatMap(current)
    }
}
