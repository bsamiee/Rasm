internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct EdgeSnap: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Area: Hashable, Codable, Sendable {
        public static let halvesAndThirds: [Self] =
            [DisplayDirection.left, .right].flatMap { edge in strip(edge, [edge.snapRegions.low, edge.snapRegions.side, edge.snapRegions.side, edge.snapRegions.high]) }
            + strip(.up, (0..<3).map { column in WindowPlacement.gridRegion(columns: 3, column: column) })
            + strip(.down, (0..<2).map { column in WindowPlacement.gridRegion(columns: 2, column: column) })

        public let edge: DisplayDirection
        public let triggerRange: ClosedRange<Double>
        public let region: CGRect

        public static func grid(columns: Int, rows: Int = 1) -> [Self] {
            let (columns, rows) = (max(1, columns), max(1, rows))
            let cell = { (column: Int, row: Int) in WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row) }
            return strip(.up, (0..<columns).map { column in cell(column, 0) }) + strip(.down, (0..<columns).map { column in cell(column, rows - 1) })
                + strip(.left, (0..<rows).map { row in cell(0, row) }) + strip(.right, (0..<rows).map { row in cell(columns - 1, row) })
        }

        private static func strip(_ edge: DisplayDirection, _ regions: [CGRect]) -> [Self] {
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
        public var edges: Set<DisplayDirection> = Set(DisplayDirection.allCases)
        public var snapThreshold: Double = 2
        public var cornerFraction: Double = 1.0 / 3
        public var centerHysteresis: ClosedRange<Double> = 0.45...0.55
        public var retainedCenterHysteresis: ClosedRange<Double> = 0.38...0.62
        public var squareAspectRange: ClosedRange<Double> = 0.75...4.0 / 3
        public var areaStripFraction: Double = 1.0 / 95
        public var seamStripFraction: Double = 6.0 / 95
        public var seamCrossingVelocityThreshold: Double = 420
    }

    public let displayID: Display.ID
    public let region: CGRect
    public let frame: CGRect
    public let edge: DisplayDirection

    public init?(
        at cursor: CGPoint, on display: Display, among displays: [Display] = [], velocity: CGVector = .zero, previous: Self? = nil, mode: Mode = .edgeAndCorner, policy: Policy = Policy(),
        padding: PaddingPolicy = PaddingPolicy()
    ) {
        let (bounds, usable) = (display.bounds, display.usableBounds)
        let normalized = CGPoint(x: min(max((cursor.x - usable.minX) / usable.width, 0), 1), y: min(max((cursor.y - usable.minY) / usable.height, 0), 1))
        let depth = { (edge: DisplayDirection) -> CGFloat in bounds.facing(edge).maxX - cursor.applying(edge.outward).x }
        let near = { (edge: DisplayDirection, fraction: CGFloat) -> Bool in
            let menuBar: CGFloat =
                switch edge {
                case .up: max(0, usable.minY - bounds.minY) / 2
                case .left, .right, .down: 0
                }
            return policy.edges.contains(edge) && depth(edge) <= max(policy.snapThreshold, usable.facing(edge).width * fraction, menuBar)
        }
        let crossing = displays.lazy.filter { other in other.id != display.id && other.isUsable }.contains { other in
            DisplayDirection.allCases.contains { edge in
                let (origin, neighbor, point) = (bounds.facing(edge), other.bounds.facing(edge), cursor.applying(edge.outward))
                let speed = CGPoint(x: velocity.dx, y: velocity.dy).applying(edge.outward).x
                let seam = max(policy.snapThreshold, usable.facing(edge).width * policy.seamStripFraction)
                return depth(edge) <= seam && abs(neighbor.minX - origin.maxX) <= seam && speed >= policy.seamCrossingVelocityThreshold && max(origin.minY, neighbor.minY) <= point.y
                    && point.y <= min(origin.maxY, neighbor.maxY)
            }
        }
        let eligible = display.isUsable && usable.isFiniteNonEmpty && DisplayDirection.allCases.allSatisfy { edge in depth(edge) >= 0 } && !crossing
        let corner = { (edge: DisplayDirection) -> (region: CGRect, edge: DisplayDirection)? in
            switch normalized.applying(edge.outward).y {
            case let position where position < policy.cornerFraction: (edge.snapRegions.low, edge)
            case let position where position > 1 - policy.cornerFraction: (edge.snapRegions.high, edge)
            case _: nil
            }
        }
        let side = { (edge: DisplayDirection) -> (region: CGRect, edge: DisplayDirection) in
            let position = normalized.applying(edge.outward).y
            let retained = previous.map { prior in prior.displayID == display.id && prior.edge == edge && prior.region == edge.snapRegions.third } ?? false
            let centered = policy.centerHysteresis.contains(position) || retained && policy.retainedCenterHysteresis.contains(position)
            return (policy.squareAspectRange.contains(usable.width / max(1, usable.height)) && centered ? edge.snapRegions.third : edge.snapRegions.side, edge)
        }
        let detected: (region: CGRect, edge: DisplayDirection)? =
            switch mode {
            case .edgeAndCorner where eligible:
                [DisplayDirection.up, .down, .left, .right].lazy.filter { edge in near(edge, 0) }.compactMap(corner).first ?? DisplayDirection.allCases.first { edge in near(edge, 0) }.map(side)
            case .areas(let areas) where eligible:
                areas.first { area in near(area.edge, policy.areaStripFraction) && area.triggerRange.contains(normalized.applying(area.edge.outward).y) }.map { area in (area.region, area.edge) }
            case .edgeAndCorner, .areas, .zones: nil
            }
        switch detected.flatMap({ region, edge in
            WindowPlacement(.region(rect: region), in: display.paddedBounds(using: padding), padding: padding).map { placement in (region, placement.frame, edge) }
        }) {
        case (let region, let frame, let edge)?: (displayID, self.region, self.frame, self.edge) = (display.id, region, frame, edge)
        case nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DisplayDirection {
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
