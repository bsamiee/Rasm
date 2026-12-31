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
                return strip(edge, [regions.low, regions.side, regions.side, regions.high])
            } + strip(.up, (0..<3).map { column in WindowPlacement.gridRegion(columns: 3, column: column) })
            + strip(.down, (0..<2).map { column in WindowPlacement.gridRegion(columns: 2, column: column) })

        public let edge: Direction
        public let triggerRange: ClosedRange<Double>
        public let region: CGRect

        public static func grid(columns: Int, rows: Int = 1) -> [Self] {
            let (columns, rows) = (max(1, columns), max(1, rows))
            let cell = { (column: Int, row: Int) in WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row) }
            return strip(.up, (0..<columns).map { column in cell(column, 0) }) + strip(.down, (0..<columns).map { column in cell(column, rows - 1) })
                + strip(.left, (0..<rows).map { row in cell(0, row) }) + strip(.right, (0..<rows).map { row in cell(columns - 1, row) })
        }

        private static func strip(_ edge: Direction, _ regions: [CGRect]) -> [Self] {
            let count = Double(regions.count)
            return regions.indexed().map { index, region in Self(edge: edge, triggerRange: Double(index) / count...Double(index + 1) / count, region: region) }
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
        public var cornerFraction: Double = 1.0 / 3
        public var centerHysteresis: ClosedRange<Double> = 0.45...0.55
        public var retainedCenterHysteresis: ClosedRange<Double> = 0.38...0.62
        public var squareAspectRange: ClosedRange<Double> = 0.75...4.0 / 3
        public var areaStripFraction: Double = 1.0 / 95
        public var seamStripFraction: Double = 6.0 / 95
        public var seamCrossingVelocityThreshold: Double = 420
    }

    package struct Candidate: Hashable, Sendable {
        package let displayID: Display.ID
        package let edge: Direction
        package let region: CGRect
    }

    private let candidate: Candidate
    public let frame: CGRect

    public init?(
        at cursor: CGPoint, on display: Display, among displays: [Display] = [], velocity: CGVector = .zero, previous: Self? = nil, mode: Mode = .edgeAndCorner, policy: Policy = Policy(),
        padding: PaddingPolicy = PaddingPolicy()
    ) {
        let candidate = Candidate(at: cursor, on: display, among: displays, velocity: velocity, previous: previous?.candidate, mode: mode, policy: policy)
        switch candidate.flatMap({ candidate in WindowPlacement(.region(rect: candidate.region), on: display, padding: padding).map { placement in (candidate, placement.frame) } }) {
        case (let candidate, let frame)?: (self.candidate, self.frame) = (candidate, frame)
        case nil: return nil
        }
    }

    public var displayID: Display.ID { candidate.displayID }
    public var edge: Direction { candidate.edge }
    public var region: CGRect { candidate.region }
}

extension EdgeSnap.Candidate {
    package init?(
        at cursor: CGPoint, on display: Display, among displays: [Display] = [], velocity: CGVector = .zero, previous: Self? = nil, mode: EdgeSnap.Mode = .edgeAndCorner,
        policy: EdgeSnap.Policy = EdgeSnap.Policy()
    ) {
        let (bounds, usable) = (display.bounds, display.usableBounds)
        let point = cursor.clamped(to: usable)
        let position = { (edge: Direction) in edge.axis == .horizontal ? (point.y - usable.minY) / usable.height : (point.x - usable.minX) / usable.width }
        let threshold = { (edge: Direction, fraction: CGFloat) in max(policy.snapThreshold, usable.size[keyPath: edge.axis.length] * fraction) }
        let reaches = { (edge: Direction, fraction: CGFloat) -> Bool in
            let reserved = edge == .up ? max(0, usable.minY - bounds.minY) / 2 : 0
            let distance = bounds[keyPath: edge.coordinate] - (edge.axis == .horizontal ? cursor.x : cursor.y)
            return policy.edges.contains(edge) && abs(distance) <= max(threshold(edge, fraction), reserved)
        }
        let crosses = { (edge: Direction) -> Bool in
            let (origin, point) = (bounds.facing(edge), cursor.applying(edge.outward))
            let seam = threshold(edge, policy.seamStripFraction)
            return origin.maxX - point.x <= seam && CGPoint(x: velocity.dx, y: velocity.dy).applying(edge.outward).x >= policy.seamCrossingVelocityThreshold
                && displays.contains { other in
                    let neighbor = other.bounds.facing(edge)
                    return other.id != display.id && other.isUsable && abs(neighbor.minX - origin.maxX) <= seam && neighbor.minY <= point.y && point.y <= neighbor.maxY
                }
        }
        let isEligible =
            mode != .zones && mode != .areas([]) && cursor.isFinite && display.isUsable && usable.isFiniteNonEmpty && cursor.clamped(to: bounds) == cursor
            && (displays.isEmpty || !Direction.allCases.contains(where: crosses))
        let snapped = { (edge: Direction, region: CGRect) in Self(displayID: display.id, edge: edge, region: region) }
        let corner = { (edge: Direction) -> Self? in
            switch position(edge) {
            case let position where position < policy.cornerFraction: snapped(edge, edge.snapRegions.low)
            case let position where position > 1 - policy.cornerFraction: snapped(edge, edge.snapRegions.high)
            default: nil
            }
        }
        let side = { (edge: Direction) -> Self in
            let (position, third) = (position(edge), snapped(edge, edge.snapRegions.third))
            let isCentered = policy.centerHysteresis.contains(position) || previous == third && policy.retainedCenterHysteresis.contains(position)
            return policy.squareAspectRange.contains(usable.width / usable.height) && isCentered ? third : snapped(edge, edge.snapRegions.side)
        }
        let found: Self? =
            switch mode {
            case .edgeAndCorner where isEligible:
                [Direction.up, .down, .left, .right].lazy.filter { edge in reaches(edge, 0) }.firstNonNil(corner) ?? Direction.allCases.first { edge in reaches(edge, 0) }.map(side)
            case .areas(let areas) where isEligible:
                areas.first { area in reaches(area.edge, policy.areaStripFraction) && area.triggerRange.contains(position(area.edge)) }.map { area in snapped(area.edge, area.region) }
            case .edgeAndCorner, .areas, .zones: nil
            }
        switch found {
        case let found?: self = found
        case nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Direction {
    fileprivate var snapRegions: (low: CGRect, high: CGRect, third: CGRect, side: CGRect) {
        let cell = { (column: Int, row: Int) in WindowPlacement.gridRegion(columns: 2, rows: 2, column: column, row: row) }
        return switch self {
        case .left: (cell(0, 0), cell(0, 1), WindowPlacement.gridRegion(columns: 3), WindowPlacement.gridRegion(columns: 2))
        case .right: (cell(1, 0), cell(1, 1), WindowPlacement.gridRegion(columns: 3, column: 2), WindowPlacement.gridRegion(columns: 2, column: 1))
        case .up: (cell(0, 0), cell(1, 0), WindowPlacement.gridRegion(rows: 3), WindowPlacement.gridRegion())
        case .down: (cell(0, 1), cell(1, 1), WindowPlacement.gridRegion(rows: 3, row: 2), WindowPlacement.gridRegion(rows: 2, row: 1))
        }
    }
}
