package import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

private struct DisplayPerimeter {
    // --- [GRID]

    typealias Cell = SIMD2<Int>

    private let xs: [CGFloat]
    private let ys: [CGFloat]
    private let occupants: [Cell: [Int]]
    private let solid: Set<Cell>
    let displays: [Display]

    init(_ displays: [Display]) {
        let xs = Set(displays.flatMap { display in [display.bounds.minX, display.bounds.maxX] }).sorted()
        let ys = Set(displays.flatMap { display in [display.bounds.minY, display.bounds.maxY] }).sorted()
        let corner = CGPoint(x: xs.first ?? 0, y: ys.first ?? 0)
        let prioritized = displays.sorted { first, second in
            Self.startRank(first, from: corner) < Self.startRank(second, from: corner)
        }
        let occupants = prioritized.enumerated().reduce(into: [Cell: [Int]]()) { cells, record in
            let bounds = record.element.bounds
            let columns = xs.dropLast().indices.filter { column in bounds.minX <= xs[column] && xs[column] < bounds.maxX }
            let rows = ys.dropLast().indices.filter { row in bounds.minY <= ys[row] && ys[row] < bounds.maxY }
            for row in rows {
                for column in columns { cells[Cell(column, row), default: []].append(record.offset) }
            }
        }
        self.xs = xs
        self.ys = ys
        self.displays = prioritized
        self.occupants = occupants
        self.solid = Self.closingGaps(Set(occupants.keys))
    }

    private static func startRank(_ display: Display, from corner: CGPoint) -> (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, Display.ID) {
        let bounds = display.bounds
        return (hypot(bounds.minX - corner.x, bounds.minY - corner.y), bounds.minX, bounds.minY, -bounds.width, -bounds.height, display.id)
    }

    private static func closingGaps(_ occupied: Set<Cell>) -> Set<Cell> {
        var solid = occupied
        while true {
            let rows = spanning(solid, along: \.x)
            let columns = spanning(rows, along: \.y)
            guard columns.count > solid.count else { return solid }
            solid = columns
        }
    }

    private static func spanning(_ cells: Set<Cell>, along axis: WritableKeyPath<Cell, Int>) -> Set<Cell> {
        let spans: [Cell: ClosedRange<Int>] = Dictionary(
            cells.map { cell in
                let coordinate = cell[keyPath: axis]
                var line = cell
                line[keyPath: axis] = 0
                return (line, coordinate...coordinate)
            },
            uniquingKeysWith: { first, second in
                min(first.lowerBound, second.lowerBound)...max(first.upperBound, second.upperBound)
            },
        )
        return Set(
            spans.flatMap { line, span in
                span.map { coordinate in
                    var cell = line
                    cell[keyPath: axis] = coordinate
                    return cell
                }
            }
        )
    }

    // --- [CONTOURS]

    private struct Side: Hashable {
        let cell: Cell
        let outward: DesktopGeometry.Direction

        func successor(in solid: Set<Cell>) -> Self {
            let turns = outward.turns
            let forward = cell &+ turns.right.gridOffset
            guard solid.contains(forward) else { return Self(cell: cell, outward: turns.right) }
            let diagonal = forward &+ outward.gridOffset
            guard solid.contains(diagonal) else { return Self(cell: forward, outward: outward) }
            return Self(cell: diagonal, outward: turns.left)
        }
    }

    func outerRing() -> [Int] {
        let starts = solid.filter { cell in !solid.contains(cell &+ DesktopGeometry.Direction.up.gridOffset) }
            .sorted { first, second in (first.y, first.x) < (second.y, second.x) }
        var traced = Set<Side>()
        let contours = starts.compactMap { cell -> (start: Int, visits: [Int])? in
            let start = Side(cell: cell, outward: .up)
            guard !traced.contains(start) else { return nil }
            let outline = Array(
                sequence(first: start) { side in
                    let next = side.successor(in: solid)
                    return next == start ? nil : next
                }
            )
            traced.formUnion(outline)
            let visits = displayVisits(on: outline)
            return visits.first.map { first in (start: first, visits: visits) }
        }
        var visited = Set<Int>()
        return contours.sorted { first, second in first.start < second.start }
            .flatMap(\.visits)
            .filter { index in visited.insert(index).inserted }
    }

    private func displayVisits(on outline: [Side]) -> [Int] {
        typealias Contact = (displays: [Int], rank: (Int, Int, Int, Int))
        let contacts = outline.enumerated().compactMap { index, side -> Contact? in
            let displays = exposed(at: side)
            guard let first = displays.first else { return nil }
            let top = side.outward == .up
            return (displays: displays, rank: (first, top ? 0 : 1, top ? side.cell.x : index, index))
        }
        guard let start = contacts.indices.min(by: { first, second in contacts[first].rank < contacts[second].rank }) else { return [] }
        return contacts[start...].flatMap(\.displays) + contacts[..<start].flatMap(\.displays)
    }

    private func exposed(at side: Side) -> [Int] {
        var cell = side.cell
        while solid.contains(cell) {
            if let displays = occupants[cell] {
                return displays.filter { index in
                    let bounds = self.displays[index].bounds
                    let (depth, span) =
                        switch side.outward {
                            case .left: (bounds.minX - xs[side.cell.x], bounds.width)
                            case .right: (xs[side.cell.x + 1] - bounds.maxX, bounds.width)
                            case .up: (bounds.minY - ys[side.cell.y], bounds.height)
                            case .down: (ys[side.cell.y + 1] - bounds.maxY, bounds.height)
                        }
                    return depth < span / 2
                }
            }
            cell = cell &- side.outward.gridOffset
        }
        return []
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum DesktopGeometry {
    // --- [DIRECTION]

    package enum Direction: Hashable, Sendable {
        case left, right, up, down

        fileprivate func project(_ frame: CGRect) -> (center: CGFloat, leading: CGFloat, cross: Range<CGFloat>) {
            switch self {
                case .left: (-frame.midX, -frame.maxX, frame.minY..<frame.maxY)
                case .right: (frame.midX, frame.minX, frame.minY..<frame.maxY)
                case .up: (-frame.midY, -frame.maxY, frame.minX..<frame.maxX)
                case .down: (frame.midY, frame.minY, frame.minX..<frame.maxX)
            }
        }

        fileprivate var gridOffset: SIMD2<Int> {
            switch self {
                case .left: SIMD2(-1, 0)
                case .right: SIMD2(1, 0)
                case .up: SIMD2(0, -1)
                case .down: SIMD2(0, 1)
            }
        }

        fileprivate var turns: (right: Self, left: Self) {
            switch self {
                case .left: (.up, .down)
                case .right: (.down, .up)
                case .up: (.right, .left)
                case .down: (.left, .right)
            }
        }
    }

    package enum Origin<ID> {
        case point(coreGraphics: CGPoint)
        case frame(coreGraphics: CGRect, excluding: ID, minimumSharedSpan: Overlap, wraps: Bool)
    }

    package enum Overlap: Sendable {
        case absolute(CGFloat)
        case fraction(CGFloat)

        fileprivate func accepts(_ amount: CGFloat, of reference: CGFloat) -> Bool {
            guard amount > 0 else { return false }
            return switch self {
                case .absolute(let minimum): amount > minimum
                case .fraction(let minimum): amount / reference > minimum
            }
        }
    }

    package static func directionalTarget<Item, ID: Equatable>(
        from origin: Origin<ID>,
        toward direction: Direction,
        in candidates: some Collection<Item>,
        id: KeyPath<Item, ID>,
        coreGraphicsFrame: (Item) -> CGRect,
    ) -> Item? {
        typealias Rank = (phase: Int, distance: CGFloat)
        let frame: CGRect
        let alignment: (id: ID, minimum: Overlap, wraps: Bool)?
        switch origin {
            case .point(let point) where point.x.isFinite && point.y.isFinite:
                frame = CGRect(origin: point, size: .zero)
                alignment = nil
            case .frame(let bounds, let id, let minimum, let wraps) where isUsable(bounds):
                frame = bounds
                alignment = (id, minimum, wraps)
            case .point, .frame: return nil
        }
        let source = direction.project(frame)
        let best = candidates.reduce(nil as (item: Item, rank: Rank)?) { best, candidate in
            let target = coreGraphicsFrame(candidate)
            guard isUsable(target), alignment.map({ rule in candidate[keyPath: id] != rule.id }) != false else { return best }
            let projected = direction.project(target)
            let aligned =
                alignment.map { rule in
                    let shared = projected.cross.clamped(to: source.cross)
                    let span = shared.upperBound - shared.lowerBound
                    return shared == projected.cross || rule.minimum.accepts(span, of: source.cross.upperBound - source.cross.lowerBound)
                } ?? true
            let rank: Rank
            if projected.center > source.center {
                rank = (aligned ? 0 : 1, hypot(target.midX - frame.midX, target.midY - frame.midY))
            } else if alignment?.wraps == true {
                rank = (aligned ? 2 : 3, projected.leading)
            } else {
                return best
            }
            if let best, !(rank < best.rank) { return best }
            return (item: candidate, rank: rank)
        }
        return best?.item
    }

    // --- [PERIMETER]

    static func clockwise(_ displays: [Display]) -> [Display] {
        let rings = sequence(state: displays) { pending -> [Display]? in
            guard pending.count > 1 else { return pending.popLast().map { display in [display] } }
            let perimeter = DisplayPerimeter(pending)
            let ring = perimeter.outerRing()
            let visited = Set(ring)
            pending = perimeter.displays.enumerated().compactMap { index, display in visited.contains(index) ? nil : display }
            return ring.map { index in perimeter.displays[index] }
        }
        return Array(rings.joined())
    }

    // --- [INTERSECTION]

    package static func stackTarget<Item, ID: Equatable>(
        from current: Item?,
        in frontToBack: some BidirectionalCollection<Item>,
        id: KeyPath<Item, ID>,
        coreGraphicsFrame: (Item) -> CGRect,
        minimumSharedArea: Overlap,
    ) -> Item? {
        guard let current else { return frontToBack.last { item in isUsable(coreGraphicsFrame(item)) } }
        let frame = coreGraphicsFrame(current)
        guard isUsable(frame) else { return nil }
        let currentID = current[keyPath: id]
        let area = frame.width * frame.height
        return frontToBack.last { candidate in
            let target = coreGraphicsFrame(candidate)
            return candidate[keyPath: id] != currentID && isUsable(target)
                && minimumSharedArea.accepts(intersectionArea(frame, target), of: min(area, target.width * target.height))
        }
    }

    package static func greatestOverlap<Item>(
        with frame: CGRect,
        in candidates: some Collection<Item>,
        bounds: (Item) -> CGRect,
    ) -> Item? {
        guard isUsable(frame) else { return nil }
        let best = candidates.reduce(nil as (item: Item, area: CGFloat)?) { best, candidate in
            let target = bounds(candidate)
            guard isUsable(target) else { return best }
            let area = intersectionArea(frame, target)
            return area > (best?.area ?? 0) ? (item: candidate, area: area) : best
        }
        return best?.item
    }

    package static func isUsable(_ frame: CGRect) -> Bool {
        !frame.isInfinite && frame.minX < frame.maxX && frame.minY < frame.maxY
            && frame.minX.isFinite && frame.maxX.isFinite && frame.minY.isFinite && frame.maxY.isFinite
            && frame.width.isFinite && frame.height.isFinite
    }

    private static func intersectionArea(_ first: CGRect, _ second: CGRect) -> CGFloat {
        let intersection = first.intersection(second)
        return intersection.isEmpty ? 0 : intersection.width * intersection.height
    }

    // --- [NORMALIZATION]

    static func normalized(_ frame: CGRect, in bounds: CGRect) -> CGRect? {
        guard isUsable(frame), isUsable(bounds) else { return nil }
        let fraction = CGRect(
            x: (frame.minX - bounds.minX) / bounds.width,
            y: (frame.minY - bounds.minY) / bounds.height,
            width: frame.width / bounds.width,
            height: frame.height / bounds.height,
        )
        return isUsable(fraction) ? fraction : nil
    }
}
