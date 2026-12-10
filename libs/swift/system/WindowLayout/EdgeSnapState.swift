public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public enum SnapMode: String, Hashable, Codable, Sendable {
    case edgeAndCorner
    case compoundGrid
    case zones
}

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
        Self(edge: .minY, triggerRange: 0.0...0.33, region: WindowPlacement.leftThird),
        Self(edge: .minY, triggerRange: 0.33...0.67, region: WindowPlacement.centerThird),
        Self(edge: .minY, triggerRange: 0.67...1.0, region: WindowPlacement.rightThird),
        Self(edge: .maxY, triggerRange: 0.0...0.5, region: WindowPlacement.leftHalf),
        Self(edge: .maxY, triggerRange: 0.5...1.0, region: WindowPlacement.rightHalf),
    ]

    // --- [INITIALIZATION]

    public init(edge: LayoutEdge, triggerRange: ClosedRange<Double>, region: CGRect) {
        self.edge = edge
        self.triggerRange = triggerRange
        self.region = region
    }
}

public struct SeamCrossingGuard: Hashable, Sendable {
    public let velocityThreshold: Double

    public init(velocityThreshold: Double = 420) {
        self.velocityThreshold = velocityThreshold
    }

    public func isCrossing(
        cursor: CGPoint,
        velocity: CGVector,
        from origin: CGRect,
        toward neighbor: CGRect,
        snapMargin: Double,
    ) -> Bool {
        let touchesRight = abs(origin.maxX - neighbor.minX) <= snapMargin && cursor.x >= origin.maxX - snapMargin
        let touchesLeft = abs(origin.minX - neighbor.maxX) <= snapMargin && cursor.x <= origin.minX + snapMargin
        let touchesBottom = abs(origin.maxY - neighbor.minY) <= snapMargin && cursor.y >= origin.maxY - snapMargin
        let touchesTop = abs(origin.minY - neighbor.maxY) <= snapMargin && cursor.y <= origin.minY + snapMargin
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
    public let squareAspectRange: ClosedRange<Double>
    public let suppressTopEdgeForMissionControl: Bool
    public let seamCrossingVelocityThreshold: Double

    // --- [CONSTANTS]

    public static let standard = Self(
        snapThreshold: 2,
        compoundStripFraction: 1.0 / 95.0,
        compoundWideStripFraction: 6.0 / 95.0,
        cornerFraction: 1.0 / 3.0,
        centerHysteresis: 0.45...0.55,
        squareAspectRange: 0.75...1.3333333,
        suppressTopEdgeForMissionControl: false,
        seamCrossingVelocityThreshold: 420,
    )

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
    ) {
        self.snapThreshold = snapThreshold
        self.compoundStripFraction = compoundStripFraction
        self.compoundWideStripFraction = compoundWideStripFraction
        self.cornerFraction = cornerFraction
        self.centerHysteresis = centerHysteresis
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
        velocity: CGVector = .zero,
        otherDisplays: [DisplayTarget] = [],
        compoundAreas: [CompoundSnapArea]? = nil,
        previous: Self? = nil,
        policy: EdgeSnapPolicy = .standard,
    ) -> Self? {
        let usable = target.usableBounds
        guard usable.width > 0, usable.height > 0, target.bounds.contains(cursor) else { return nil }
        let guardChecker = SeamCrossingGuard(velocityThreshold: policy.seamCrossingVelocityThreshold)
        let seamMargin = max(policy.snapThreshold, usable.width * policy.compoundWideStripFraction)
        let isCrossingSeam = otherDisplays.contains { other in
            guardChecker.isCrossing(cursor: cursor, velocity: velocity, from: target.bounds, toward: other.bounds, snapMargin: seamMargin)
        }
        guard !isCrossingSeam else { return nil }

        let menubarHeight = max(0, usable.minY - target.bounds.minY)
        let topThreshold = max(menubarHeight / 2, policy.snapThreshold)
        let nearLeft = cursor.x <= target.bounds.minX + policy.snapThreshold
        let nearRight = cursor.x >= target.bounds.maxX - policy.snapThreshold
        let nearTop = !policy.suppressTopEdgeForMissionControl && cursor.y <= target.bounds.minY + topThreshold
        let nearBottom = cursor.y >= target.bounds.maxY - policy.snapThreshold

        let normalizedX = (cursor.x - usable.minX) / usable.width
        let normalizedY = (cursor.y - usable.minY) / usable.height
        let edgeDetected = detectEdge(
            nearLeft: nearLeft,
            nearRight: nearRight,
            nearTop: nearTop,
            nearBottom: nearBottom,
            normalizedX: normalizedX,
            normalizedY: normalizedY,
            usable: usable,
            previous: previous,
            policy: policy,
        )
        if let edgeDetected {
            let preview = WindowPlacement.resolve(edgeDetected.action, in: usable)?.frame ?? usable
            return Self(displayID: target.displayID, action: edgeDetected.action, previewFrame: preview, activeEdge: edgeDetected.edge)
        }
        guard let compoundAreas else { return nil }
        let stripMarginX = max(policy.snapThreshold, usable.width * policy.compoundStripFraction)
        let stripMarginY = max(policy.snapThreshold, usable.height * policy.compoundStripFraction)
        let matched = compoundAreas.first { area in
            switch area.edge {
                case .minX: cursor.x <= target.bounds.minX + stripMarginX && area.triggerRange.contains(normalizedY)
                case .maxX: cursor.x >= target.bounds.maxX - stripMarginX && area.triggerRange.contains(normalizedY)
                case .minY: !policy.suppressTopEdgeForMissionControl && cursor.y <= target.bounds.minY + max(menubarHeight / 2, stripMarginY) && area.triggerRange.contains(normalizedX)
                case .maxY: cursor.y >= target.bounds.maxY - stripMarginY && area.triggerRange.contains(normalizedX)
            }
        }
        guard let matched else { return nil }
        let action: WindowAction = .snapRegion(rect: matched.region)
        let preview = WindowPlacement.resolve(action, in: usable)?.frame ?? usable
        return Self(displayID: target.displayID, action: action, previewFrame: preview, activeEdge: matched.edge.rectEdge)
    }

    // --- [EDGE_DETECTION]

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
        let wasCenterRegion: Bool =
            switch previous?.action {
                case .snapRegion(let rect): abs(rect.width - (1.0 / 3.0)) < 0.02 || abs(rect.height - (1.0 / 3.0)) < 0.02
                default: false
            }
        let inThirdsCenterX = policy.centerHysteresis.contains(normalizedX) || (wasCenterRegion && (0.38...0.62).contains(normalizedX))
        let inThirdsCenterY = policy.centerHysteresis.contains(normalizedY) || (wasCenterRegion && (0.38...0.62).contains(normalizedY))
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
