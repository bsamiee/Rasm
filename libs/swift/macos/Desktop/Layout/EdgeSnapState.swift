internal import Algorithms
public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

extension DisplayDirection {
    fileprivate var snapRegions: (low: CGRect, high: CGRect, third: CGRect, side: CGRect) {
        let quadrant = { (column: Int, row: Int) in WindowPlacement.gridRegion(columns: 2, rows: 2, column: column, row: row) }
        return switch self {
        case .left: (quadrant(0, 0), quadrant(0, 1), WindowPlacement.leftThird, WindowPlacement.leftHalf)
        case .right: (quadrant(1, 0), quadrant(1, 1), WindowPlacement.rightThird, WindowPlacement.rightHalf)
        case .up: (quadrant(0, 0), quadrant(1, 0), WindowPlacement.gridRegion(columns: 1, rows: 3, column: 0, row: 0), WindowPlacement.maximize)
        case .down: (quadrant(0, 1), quadrant(1, 1), WindowPlacement.gridRegion(columns: 1, rows: 3, column: 0, row: 2), WindowPlacement.bottomHalf)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CompoundSnapArea: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let edge: DisplayDirection
    public let triggerRange: ClosedRange<Double>
    public let region: CGRect

    // --- [CONSTANTS]

    public static let halvesAndThirds: [Self] =
        [DisplayDirection.left, .right].flatMap { edge in strip(edge, [edge.snapRegions.low, edge.snapRegions.side, edge.snapRegions.side, edge.snapRegions.high]) }
        + strip(.up, [WindowPlacement.leftThird, WindowPlacement.centerThird, WindowPlacement.rightThird]) + strip(.down, [WindowPlacement.leftHalf, WindowPlacement.rightHalf])
    public static let fourths = grid(columns: 4, rows: 1)
    public static let sixths = grid(columns: 3, rows: 2)
    public static let eighths = grid(columns: 4, rows: 2)

    // --- [INITIALIZATION]

    public init(edge: DisplayDirection, triggerRange: ClosedRange<Double>, region: CGRect) {
        self.edge = edge
        self.triggerRange = triggerRange
        self.region = region
    }

    // --- [CATALOG]

    public static func grid(columns: Int, rows: Int) -> [Self] {
        let (columns, rows) = (max(1, columns), max(1, rows))
        let cell = { (column: Int, row: Int) in WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row) }
        return strip(.up, (0..<columns).map { column in cell(column, 0) }) + strip(.down, (0..<columns).map { column in cell(column, rows - 1) }) + strip(.left, (0..<rows).map { row in cell(0, row) })
            + strip(.right, (0..<rows).map { row in cell(columns - 1, row) })
    }

    private static func strip(_ edge: DisplayDirection, _ regions: [CGRect]) -> [Self] {
        let count = Double(regions.count)
        return regions.indexed().map { index, region in Self(edge: edge, triggerRange: Double(index) / count...Double(index + 1) / count, region: region) }
    }
}

public enum SnapMode: Hashable, Codable, Sendable {
    case edgeAndCorner
    case compoundGrid(areas: [CompoundSnapArea])
    case zones
}

public struct EdgeSnapPolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let edges: Set<DisplayDirection>
    public let snapThreshold: Double
    public let cornerFraction: Double
    public let centerHysteresis: ClosedRange<Double>
    public let retainedCenterHysteresis: ClosedRange<Double>
    public let squareAspectRange: ClosedRange<Double>
    public let compoundStripFraction: Double
    public let seamStripFraction: Double
    public let seamCrossingVelocityThreshold: Double

    // --- [CONSTANTS]

    public static let standard = Self()

    // --- [INITIALIZATION]

    public init(
        edges: Set<DisplayDirection> = Set(DisplayDirection.allCases), snapThreshold: Double = 2, cornerFraction: Double = 1.0 / 3.0, centerHysteresis: ClosedRange<Double> = 0.45...0.55,
        retainedCenterHysteresis: ClosedRange<Double> = 0.38...0.62, squareAspectRange: ClosedRange<Double> = 0.75...(4.0 / 3.0), compoundStripFraction: Double = 1.0 / 95.0,
        seamStripFraction: Double = 6.0 / 95.0, seamCrossingVelocityThreshold: Double = 420
    ) {
        self.edges = edges
        self.snapThreshold = snapThreshold
        self.cornerFraction = cornerFraction
        self.centerHysteresis = centerHysteresis
        self.retainedCenterHysteresis = retainedCenterHysteresis
        self.squareAspectRange = squareAspectRange
        self.compoundStripFraction = compoundStripFraction
        self.seamStripFraction = seamStripFraction
        self.seamCrossingVelocityThreshold = seamCrossingVelocityThreshold
    }
}

public struct EdgeSnapState: Hashable, Sendable {
    // --- [PROPERTIES]

    public let displayID: DisplayFrame.ID
    public let region: CGRect
    public let previewFrame: CGRect
    public let activeEdge: DisplayDirection

    public var action: WindowAction { .region(rect: region) }

    // --- [OPERATIONS]

    public static func resolve(
        cursor: CGPoint, on display: DisplayFrame, mode: SnapMode = .edgeAndCorner, velocity: CGVector = .zero, otherDisplays: [DisplayFrame] = [], previous: Self? = nil,
        policy: EdgeSnapPolicy = .standard
    ) -> Self? {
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
        let crossing = otherDisplays.lazy.filter { other in other.id != display.id && other.isUsable }.contains { other in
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
            let retained = previous.map { prior in prior.displayID == display.id && prior.activeEdge == edge && prior.region == edge.snapRegions.third } ?? false
            let centered = policy.centerHysteresis.contains(position) || retained && policy.retainedCenterHysteresis.contains(position)
            return (policy.squareAspectRange.contains(usable.width / max(1, usable.height)) && centered ? edge.snapRegions.third : edge.snapRegions.side, edge)
        }
        let detected: (region: CGRect, edge: DisplayDirection)? =
            switch mode {
            case .edgeAndCorner where eligible:
                [DisplayDirection.up, .down, .left, .right].lazy.filter { edge in near(edge, 0) }.compactMap(corner).first ?? DisplayDirection.allCases.first { edge in near(edge, 0) }.map(side)
            case .compoundGrid(let areas) where eligible:
                areas.first { area in near(area.edge, policy.compoundStripFraction) && area.triggerRange.contains(normalized.applying(area.edge.outward).y) }.map { area in (area.region, area.edge) }
            case .edgeAndCorner, .compoundGrid, .zones: nil
            }
        return detected.flatMap { region, edge in
            WindowPlacement.resolve(.region(rect: region), in: usable).map { placement in Self(displayID: display.id, region: region, previewFrame: placement.frame, activeEdge: edge) }
        }
    }
}
