public import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

public struct CompoundSnapArea: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let edge: LayoutEdge
    public let triggerRange: ClosedRange<Double>
    public let region: CGRect

    // --- [CONSTANTS]

    public static let halvesAndThirds: [Self] = [
        Self(edge: .minX, triggerRange: 0.0...0.25, region: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)),
        Self(edge: .minX, triggerRange: 0.25...0.75, region: WindowPlacement.leftHalf),
        Self(edge: .minX, triggerRange: 0.75...1.0, region: CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5)),
        Self(edge: .maxX, triggerRange: 0.0...0.25, region: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)),
        Self(edge: .maxX, triggerRange: 0.25...0.75, region: WindowPlacement.rightHalf),
        Self(edge: .maxX, triggerRange: 0.75...1.0, region: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)),
        Self(edge: .minY, triggerRange: 0...(1.0 / 3), region: WindowPlacement.leftThird),
        Self(edge: .minY, triggerRange: (1.0 / 3)...(2.0 / 3), region: WindowPlacement.centerThird),
        Self(edge: .minY, triggerRange: (2.0 / 3)...1, region: WindowPlacement.rightThird),
        Self(edge: .maxY, triggerRange: 0.0...0.5, region: WindowPlacement.leftHalf),
        Self(edge: .maxY, triggerRange: 0.5...1.0, region: WindowPlacement.rightHalf),
    ]

    public static let fourths = grid(columns: 4, rows: 1)
    public static let sixths = grid(columns: 3, rows: 2)
    public static let eighths = grid(columns: 4, rows: 2)

    // --- [INITIALIZATION]

    public init(edge: LayoutEdge, triggerRange: ClosedRange<Double>, region: CGRect) {
        self.edge = edge
        self.triggerRange = triggerRange
        self.region = region
    }

    // --- [CATALOG]

    public static func grid(columns: Int, rows: Int) -> [Self] {
        let columns = max(1, columns)
        let rows = max(1, rows)
        return [LayoutEdge.minY, .maxY, .minX, .maxX].flatMap { edge in
            let count = edge.axis == .vertical ? columns : rows
            return (0..<count).map { index in
                let position =
                    switch edge {
                        case .minX: (column: 0, row: index)
                        case .maxX: (column: columns - 1, row: index)
                        case .minY: (column: index, row: 0)
                        case .maxY: (column: index, row: rows - 1)
                    }
                return Self(
                    edge: edge,
                    triggerRange: (Double(index) / Double(count))...(Double(index + 1) / Double(count)),
                    region: WindowPlacement.gridRegion(columns: columns, rows: rows, column: position.column, row: position.row),
                )
            }
        }
    }
}

public enum SnapMode: Hashable, Codable, Sendable {
    case edgeAndCorner
    case compoundGrid(areas: [CompoundSnapArea])
    case zones
}

public struct SeamCrossingGuard: Hashable, Sendable {
    public let velocityThreshold: Double

    public init(velocityThreshold: Double = EdgeSnapPolicy.standard.seamCrossingVelocityThreshold) {
        self.velocityThreshold = velocityThreshold
    }

    public func isCrossing(
        cursor: CGPoint,
        velocity: CGVector,
        from origin: CGRect,
        toward neighbor: CGRect,
        snapMargin: Double,
    ) -> Bool {
        let sharesVerticalSpan = cursor.y >= max(origin.minY, neighbor.minY) && cursor.y <= min(origin.maxY, neighbor.maxY)
        let sharesHorizontalSpan = cursor.x >= max(origin.minX, neighbor.minX) && cursor.x <= min(origin.maxX, neighbor.maxX)
        let touchesRight = sharesVerticalSpan && abs(origin.maxX - neighbor.minX) <= snapMargin && cursor.x >= origin.maxX - snapMargin
        let touchesLeft = sharesVerticalSpan && abs(origin.minX - neighbor.maxX) <= snapMargin && cursor.x <= origin.minX + snapMargin
        let touchesBottom = sharesHorizontalSpan && abs(origin.maxY - neighbor.minY) <= snapMargin && cursor.y >= origin.maxY - snapMargin
        let touchesTop = sharesHorizontalSpan && abs(origin.minY - neighbor.maxY) <= snapMargin && cursor.y <= origin.minY + snapMargin
        return (touchesRight && velocity.dx >= velocityThreshold)
            || (touchesLeft && velocity.dx <= -velocityThreshold)
            || (touchesBottom && velocity.dy >= velocityThreshold)
            || (touchesTop && velocity.dy <= -velocityThreshold)
    }
}

public struct EdgeSnapPolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let snapThreshold: Double
    public let compoundStripFraction: Double
    public let compoundWideStripFraction: Double
    public let cornerFraction: Double
    public let centerHysteresis: ClosedRange<Double>
    public let retainedCenterHysteresis: ClosedRange<Double>
    public let squareAspectRange: ClosedRange<Double>
    public let suppressTopEdgeForMissionControl: Bool
    public let seamCrossingVelocityThreshold: Double

    // --- [CONSTANTS]

    public static let standard = Self()

    // --- [INITIALIZATION]

    public init(
        snapThreshold: Double = 2,
        compoundStripFraction: Double = 1.0 / 95.0,
        compoundWideStripFraction: Double = 6.0 / 95.0,
        cornerFraction: Double = 1.0 / 3.0,
        centerHysteresis: ClosedRange<Double> = 0.45...0.55,
        squareAspectRange: ClosedRange<Double> = 0.75...1.3333333,
        suppressTopEdgeForMissionControl: Bool = false,
        seamCrossingVelocityThreshold: Double = 420,
        retainedCenterHysteresis: ClosedRange<Double> = 0.38...0.62,
    ) {
        self.snapThreshold = snapThreshold
        self.compoundStripFraction = compoundStripFraction
        self.compoundWideStripFraction = compoundWideStripFraction
        self.cornerFraction = cornerFraction
        self.centerHysteresis = centerHysteresis
        self.retainedCenterHysteresis = retainedCenterHysteresis
        self.squareAspectRange = squareAspectRange
        self.suppressTopEdgeForMissionControl = suppressTopEdgeForMissionControl
        self.seamCrossingVelocityThreshold = seamCrossingVelocityThreshold
    }
}

public struct EdgeSnapState<DisplayID: Hashable & Sendable>: Hashable, Sendable {
    // --- [MODELS]

    public struct DisplayTarget: Hashable, Sendable {
        public let displayID: DisplayID
        public let bounds: CGRect
        public let usableBounds: CGRect

        public init(displayID: DisplayID, bounds: CGRect, usableBounds: CGRect? = nil) {
            self.displayID = displayID
            self.bounds = bounds
            self.usableBounds = usableBounds ?? bounds
        }
    }

    public let displayID: DisplayID
    public let action: WindowAction
    public let previewFrame: CGRect
    public let activeEdge: CGRectEdge?

    // --- [OPERATIONS]

    public static func resolve(
        cursor: CGPoint,
        on target: DisplayTarget,
        mode: SnapMode,
        velocity: CGVector = .zero,
        otherDisplays: [DisplayTarget] = [],
        previous: Self? = nil,
        policy: EdgeSnapPolicy = .standard,
    ) -> Self? {
        let usable = target.usableBounds
        guard DisplayFrame.isUsableRect(usable), DisplayFrame.isUsableRect(target.bounds),
            (target.bounds.minX...target.bounds.maxX).contains(cursor.x),
            (target.bounds.minY...target.bounds.maxY).contains(cursor.y)
        else { return nil }
        let guardChecker = SeamCrossingGuard(velocityThreshold: policy.seamCrossingVelocityThreshold)
        let seamMargin = max(policy.snapThreshold, usable.width * policy.compoundWideStripFraction)
        let isCrossingSeam = otherDisplays.contains { other in
            guardChecker.isCrossing(cursor: cursor, velocity: velocity, from: target.bounds, toward: other.bounds, snapMargin: seamMargin)
        }
        guard !isCrossingSeam else { return nil }

        let menubarHeight = max(0, usable.minY - target.bounds.minY)
        let normalizedX = min(1, max(0, (cursor.x - usable.minX) / usable.width))
        let normalizedY = min(1, max(0, (cursor.y - usable.minY) / usable.height))
        let detected: (action: WindowAction, edge: CGRectEdge)? =
            switch mode {
                case .edgeAndCorner:
                    detectEdge(
                        nearLeft: cursor.x <= target.bounds.minX + policy.snapThreshold,
                        nearRight: cursor.x >= target.bounds.maxX - policy.snapThreshold,
                        nearTop: !policy.suppressTopEdgeForMissionControl && cursor.y <= target.bounds.minY + max(menubarHeight / 2, policy.snapThreshold),
                        nearBottom: cursor.y >= target.bounds.maxY - policy.snapThreshold,
                        normalizedX: normalizedX,
                        normalizedY: normalizedY,
                        usable: usable,
                        previous: previous?.displayID == target.displayID ? previous : nil,
                        policy: policy,
                    )
                case .compoundGrid(let areas):
                    detectCompound(areas, cursor: cursor, target: target, normalizedX: normalizedX, normalizedY: normalizedY, menubarHeight: menubarHeight, policy: policy)
                case .zones:
                    nil
            }
        guard let detected, let placement = WindowPlacement.resolve(detected.action, in: usable) else { return nil }
        return Self(displayID: target.displayID, action: detected.action, previewFrame: placement.frame, activeEdge: detected.edge)
    }

    public static func resolve(
        cursor: CGPoint,
        on target: DisplayTarget,
        velocity: CGVector = .zero,
        otherDisplays: [DisplayTarget] = [],
        compoundAreas: [CompoundSnapArea]? = nil,
        previous: Self? = nil,
        policy: EdgeSnapPolicy = .standard,
    ) -> Self? {
        resolve(
            cursor: cursor,
            on: target,
            mode: compoundAreas.map(SnapMode.compoundGrid(areas:)) ?? .edgeAndCorner,
            velocity: velocity,
            otherDisplays: otherDisplays,
            previous: previous,
            policy: policy,
        )
    }

    // --- [EDGE_DETECTION]

    private static func detectCompound(
        _ areas: [CompoundSnapArea],
        cursor: CGPoint,
        target: DisplayTarget,
        normalizedX: Double,
        normalizedY: Double,
        menubarHeight: Double,
        policy: EdgeSnapPolicy,
    ) -> (action: WindowAction, edge: CGRectEdge)? {
        let stripMarginX = max(policy.snapThreshold, target.usableBounds.width * policy.compoundStripFraction)
        let stripMarginY = max(policy.snapThreshold, target.usableBounds.height * policy.compoundStripFraction)
        return areas.first { area in
            switch area.edge {
                case .minX: cursor.x <= target.bounds.minX + stripMarginX && area.triggerRange.contains(normalizedY)
                case .maxX: cursor.x >= target.bounds.maxX - stripMarginX && area.triggerRange.contains(normalizedY)
                case .minY: !policy.suppressTopEdgeForMissionControl && cursor.y <= target.bounds.minY + max(menubarHeight / 2, stripMarginY) && area.triggerRange.contains(normalizedX)
                case .maxY: cursor.y >= target.bounds.maxY - stripMarginY && area.triggerRange.contains(normalizedX)
            }
        }.map { area in (.snapRegion(rect: area.region), area.edge.rectEdge) }
    }

    private static func detectEdge(
        nearLeft: Bool,
        nearRight: Bool,
        nearTop: Bool,
        nearBottom: Bool,
        normalizedX: Double,
        normalizedY: Double,
        usable: CGRect,
        previous: Self?,
        policy: EdgeSnapPolicy,
    ) -> (action: WindowAction, edge: CGRectEdge)? {
        let isSquare = policy.squareAspectRange.contains(usable.width / max(1, usable.height))
        let wasThirdRegion: Bool =
            switch previous?.action {
                case .snapRegion(let rect):
                    rect.width == WindowPlacement.leftThird.width || rect.height == WindowPlacement.leftThird.width
                default: false
            }
        let inThirdsCenterX = policy.centerHysteresis.contains(normalizedX) || (wasThirdRegion && policy.retainedCenterHysteresis.contains(normalizedX))
        let inThirdsCenterY = policy.centerHysteresis.contains(normalizedY) || (wasThirdRegion && policy.retainedCenterHysteresis.contains(normalizedY))
        let corner = policy.cornerFraction
        let topLeft = WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 0)
        let topRight = WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0)
        let bottomLeft = WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 1)
        let bottomRight = WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 1)
        return switch (nearLeft, nearRight, nearTop, nearBottom) {
            case (_, _, true, _) where normalizedX < corner: (.snapRegion(rect: topLeft), .minYEdge)
            case (_, _, true, _) where normalizedX > 1 - corner: (.snapRegion(rect: topRight), .minYEdge)
            case (_, _, _, true) where normalizedX < corner: (.snapRegion(rect: bottomLeft), .maxYEdge)
            case (_, _, _, true) where normalizedX > 1 - corner: (.snapRegion(rect: bottomRight), .maxYEdge)
            case (true, _, _, _) where normalizedY < corner: (.snapRegion(rect: topLeft), .minXEdge)
            case (true, _, _, _) where normalizedY > 1 - corner: (.snapRegion(rect: bottomLeft), .minXEdge)
            case (true, _, _, _) where isSquare && inThirdsCenterY: (.snapRegion(rect: WindowPlacement.leftThird), .minXEdge)
            case (true, _, _, _): (.snapRegion(rect: WindowPlacement.leftHalf), .minXEdge)
            case (_, true, _, _) where normalizedY < corner: (.snapRegion(rect: topRight), .maxXEdge)
            case (_, true, _, _) where normalizedY > 1 - corner: (.snapRegion(rect: bottomRight), .maxXEdge)
            case (_, true, _, _) where isSquare && inThirdsCenterY: (.snapRegion(rect: WindowPlacement.rightThird), .maxXEdge)
            case (_, true, _, _): (.snapRegion(rect: WindowPlacement.rightHalf), .maxXEdge)
            case (_, _, true, _) where isSquare && inThirdsCenterX: (.snapRegion(rect: WindowPlacement.gridRegion(columns: 1, rows: 3, column: 0, row: 0)), .minYEdge)
            case (_, _, true, _): (.snapRegion(rect: WindowPlacement.maximize), .minYEdge)
            case (_, _, _, true) where isSquare && inThirdsCenterX: (.snapRegion(rect: WindowPlacement.gridRegion(columns: 1, rows: 3, column: 0, row: 2)), .maxYEdge)
            case (_, _, _, true): (.snapRegion(rect: WindowPlacement.bottomHalf), .maxYEdge)
            case (false, false, false, false): nil
        }
    }
}
