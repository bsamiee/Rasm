internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct EdgeSnap: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Area: Hashable, Codable, Sendable {
        public static let halvesAndThirds: [Self] =
            [Direction.left, .right].flatMap { edge in
                let regions = edge.snapRegions
                return strip(edge, regions: [regions.low, regions.side, regions.side, regions.high])
            } + strip(.up, regions: (0..<3).lazy.map { column in GridCell(columns: 3, column: column).region })
            + strip(.down, regions: (0..<2).lazy.map { column in GridCell(columns: 2, column: column).region })

        public let edge: Direction
        public let triggerRange: ClosedRange<Double>
        public let region: CGRect

        public static func grid(columns: Int, rows: Int = 1) -> [Self] {
            let (columns, rows) = (max(1, columns), max(1, rows))
            let cell = { (column: Int, row: Int) in GridCell(columns: columns, rows: rows, column: column, row: row).region }
            return strip(.up, regions: (0..<columns).lazy.map { column in cell(column, 0) }) + strip(.down, regions: (0..<columns).lazy.map { column in cell(column, rows - 1) })
                + strip(.left, regions: (0..<rows).lazy.map { row in cell(0, row) }) + strip(.right, regions: (0..<rows).lazy.map { row in cell(columns - 1, row) })
        }

        public static func strip(_ edge: Direction, regions: some Collection<CGRect>) -> [Self] {
            let count = Double(regions.count)
            return regions.enumerated().map { index, region in Self(edge: edge, triggerRange: Double(index) / count...Double(index + 1) / count, region: region) }
        }
    }

    public enum Mode: Hashable, Codable, Sendable {
        case edgeAndCorner
        case areas([Area])
        case zones
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Policy: Hashable, Sendable {
        public var edges: Set<Direction> = Set(Direction.allCases)
        public var snapThreshold: Double = 2
        public var thresholds: PaddingInsets? = nil
        public var cornerFraction: Double = 1.0 / 3
        public var centerHysteresis: ClosedRange<Double> = 0.45...0.55
        public var retainedCenterHysteresis: ClosedRange<Double> = 0.38...0.62
        public var squareAspectRange: ClosedRange<Double> = 0.75...4.0 / 3
        public var areaStripFraction: Double = 1.0 / 95
        public var seamStripFraction: Double = 6.0 / 95
        public var seamCrossingVelocityThreshold: Double = 420
    }

    public struct Candidate: Hashable, Sendable {
        public let displayID: Display.ID
        public let edge: Direction
        public let region: CGRect

        public func placement(on display: Display, padding: PaddingPolicy = PaddingPolicy()) -> WindowPlacement? {
            display.id == displayID && display.isUsable ? WindowPlacement(.region(rect: region), on: display, padding: padding) : nil
        }
    }

    public let candidate: Candidate
    public let frame: CGRect

    public init?(
        at cursor: CGPoint, on display: Display, among displays: [Display] = [], velocity: CGVector = .zero, previous: Self? = nil, mode: Mode = .edgeAndCorner, policy: Policy = Policy(),
        padding: PaddingPolicy = PaddingPolicy()
    ) {
        let candidate = Candidate(at: cursor, on: display, among: displays, velocity: velocity, previous: previous?.candidate, mode: mode, policy: policy)
        switch candidate.flatMap({ candidate in candidate.placement(on: display, padding: padding).map { placement in (candidate, placement.frame) } }) {
        case let snapped?: (self.candidate, frame) = snapped
        case nil: return nil
        }
    }

    public var displayID: Display.ID { candidate.displayID }
    public var edge: Direction { candidate.edge }
    public var region: CGRect { candidate.region }
}

extension EdgeSnap.Candidate {
    public init?(
        at cursor: CGPoint, on display: Display, among displays: [Display] = [], velocity: CGVector = .zero, previous: Self? = nil, mode: EdgeSnap.Mode = .edgeAndCorner,
        policy: EdgeSnap.Policy = EdgeSnap.Policy()
    ) {
        let (bounds, usable) = (display.bounds, display.usableBounds)
        let point = cursor.clamped(to: usable)
        let position = { (edge: Direction) -> CGFloat in
            let axis = edge.axis.opposite
            return (point[keyPath: axis.coordinate] - usable[keyPath: axis.edges.near.coordinate]) / usable.size[keyPath: axis.length]
        }
        let threshold = { (edge: Direction, fraction: CGFloat) in max(policy.thresholds?[edge] ?? policy.snapThreshold, usable.size[keyPath: edge.axis.length] * fraction) }
        let reaches = { (edge: Direction, fraction: CGFloat) -> Bool in
            let reserved = max(0, bounds.facing(edge).maxX - usable.facing(edge).maxX) / 2
            return edge.distance(from: cursor, to: bounds) <= max(threshold(edge, fraction), reserved)
        }
        let crosses = { (edge: Direction) -> Bool in
            let seam = threshold(edge, policy.seamStripFraction)
            let speed = velocity[keyPath: edge.axis.delta] * CGFloat(edge.sign)
            let (along, source) = (cursor[keyPath: edge.axis.opposite.coordinate], bounds.facing(edge))
            return speed.isFinite && speed >= policy.seamCrossingVelocityThreshold && edge.distance(from: cursor, to: bounds) <= seam
                && displays.contains { other in
                    let neighbor = other.bounds.facing(edge)
                    return other.id != display.id && other.isUsable && abs(neighbor.minX - source.maxX) <= seam && neighbor.minY <= along && along <= neighbor.maxY
                        && source.verticalOverlap(with: neighbor).shared > 0
                }
        }
        let snapped = { (edge: Direction, region: CGRect) in Self(displayID: display.id, edge: edge, region: region) }
        let corner = { (edge: Direction) -> Self? in
            switch position(edge) {
            case let position where position < policy.cornerFraction: snapped(edge, edge.snapRegions.low)
            case let position where position > 1 - policy.cornerFraction: snapped(edge, edge.snapRegions.high)
            default: nil
            }
        }
        let side = { (edge: Direction) -> Self in
            let (position, regions) = (position(edge), edge.snapRegions)
            let third = snapped(edge, regions.third)
            let isCentered = policy.centerHysteresis.contains(position) || previous == third && policy.retainedCenterHysteresis.contains(position)
            return policy.squareAspectRange.contains(usable.width / usable.height) && isCentered ? third : snapped(edge, regions.side)
        }
        let reached = { (axis: LayoutAxis) in [axis.edges.near, axis.edges.far].first { policy.edges.contains($0) && reaches($0, 0) } }
        let accepts = { (area: EdgeSnap.Area) in policy.edges.contains(area.edge) && reaches(area.edge, policy.areaStripFraction) && area.triggerRange.contains(position(area.edge)) }
        let found: Self? =
            switch mode {
            case .zones: nil
            case .edgeAndCorner: reached(.vertical).flatMap(corner) ?? reached(.horizontal).flatMap(corner) ?? (reached(.horizontal) ?? reached(.vertical)).map(side)
            case .areas(let areas): areas.lazy.filter(accepts).firstNonNil { area in area.region.clippedToUnitSquare.map { region in snapped(area.edge, region) } }
            }
        switch found {
        case let found? where display.isUsable && usable.isFiniteNonEmpty && cursor.isFinite && cursor.clamped(to: bounds) == cursor && !crosses(found.edge): self = found
        case .some, nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Direction {
    fileprivate var snapRegions: (low: CGRect, high: CGRect, third: CGRect, side: CGRect) {
        let cell = { (column: Int, row: Int) in GridCell(columns: 2, rows: 2, column: column, row: row).region }
        return switch self {
        case .left: (cell(0, 0), cell(0, 1), GridCell(columns: 3).region, GridCell(columns: 2).region)
        case .right: (cell(1, 0), cell(1, 1), GridCell(columns: 3, column: 2).region, GridCell(columns: 2, column: 1).region)
        case .up: (cell(0, 0), cell(1, 0), GridCell(rows: 3).region, GridCell().region)
        case .down: (cell(0, 1), cell(1, 1), GridCell(rows: 3, row: 2).region, GridCell(rows: 2, row: 1).region)
        }
    }
}
