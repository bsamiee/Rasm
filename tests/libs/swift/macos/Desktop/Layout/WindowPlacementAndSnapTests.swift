internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import PropertyBased
internal import Tagged
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let acceptedRightThirdCases: [(CGSize, CGPoint)] = [(CGSize(width: 800, height: 1080), CGPoint(x: 1120, y: 0)), (CGSize(width: 640, height: 500), CGPoint(x: 1280, y: 0))]

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowPlacementAndSnapTests {

    // --- [PLACEMENT]

    @Test(arguments: acceptedRightThirdCases) func acceptedSnapSizePreservesTheTargetOriginExceptOnGrowingAxes(size: CGSize, origin: CGPoint) throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let target = CGRect(x: 1280, y: 0, width: 640, height: 1080)
        let region = CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1)
        let placement = try #require(WindowPlacement(.region(rect: region), in: screen))
        let frameMatches: Bool = placement.frame == target
        try #require(frameMatches)
        let accepted = try #require(placement.frame(accepting: size))
        expectNoDifference(accepted, CGRect(origin: origin, size: size))
    }

    @Test func alignedPlacementUsesTheRequestedAnchorPoint() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let aligned = try #require(WindowPlacement(.aligned(size: CGSize(width: 200, height: 100), at: CGPoint(x: 100, y: 200), alignment: CGPoint(x: 0.5, y: 1.0)), in: screen))
        expectNoDifference(aligned.frame, CGRect(x: 0, y: 100, width: 200, height: 100))
    }

    @Test func standardReasonableSizeHonorsBothRatioAndWidthLimit() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let reasonable = try #require(WindowPlacement(.reasonableSize(), in: screen))
        expectNoDifference(reasonable.frame.size, CGSize(width: 1025, height: 648))
    }

    private static let reasonableSizeCases: [((ratio: Double, maximum: CGSize), CGRect)] = [
        ((ratio: 0.5, maximum: CGSize(width: 300, height: 400)), CGRect(x: 270, y: 190, width: 300, height: 300)),
        ((ratio: 0.4, maximum: CGSize(width: 500, height: 200)), CGRect(x: 260, y: 240, width: 320, height: 200))
    ]

    @Test(arguments: Self.reasonableSizeCases) func reasonableSizeUsesInjectedPolicy(policy: (ratio: Double, maximum: CGSize), expected: CGRect) throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let reasonable = try #require(WindowPlacement(.reasonableSize(ratio: policy.ratio, maximum: policy.maximum), in: bounds))
        expectNoDifference(reasonable.frame, expected)
    }

    @Test func axisMaximizeAppliesHalfGapAtBothSelectedAxisEdges() throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let current = CGRect(x: 100, y: 140, width: 300, height: 180)
        let maximized = try #require(WindowPlacement(.maximizeAxis(axis: .horizontal), in: bounds, current: current, padding: PaddingPolicy(windowGap: 20)))
        expectNoDifference(maximized.frame, CGRect(x: 30, y: 140, width: 780, height: 180))
    }

    @Test(arguments: [(true, CGRect(x: 270, y: 250, width: 300, height: 180)), (false, CGRect(x: 280, y: 260, width: 280, height: 160))]) func centeringHonorsInnerGapPolicy(
        skipGap: Bool, expected: CGRect
    ) throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let current = CGRect(x: 100, y: 140, width: 300, height: 180)
        let centered = try #require(
            WindowPlacement(
                .custom(placement: CustomPlacement(position: .anchor(anchor: .center))), in: bounds, current: current, padding: PaddingPolicy(windowGap: 20, skipInnerGapForCentering: skipGap)))
        expectNoDifference(centered.frame, expected)
    }

    @Test func proportionalPlacementUsesBothInsetDisplayFrames() throws {
        let source = CGRect(x: 100, y: 20, width: 800, height: 720)
        let target = CGRect(x: 1300, y: -80, width: 1600, height: 920)
        let current = CGRect(x: 300, y: 200, width: 400, height: 360)
        let placement = try #require(WindowPlacement(.proportional(from: source), in: target, current: current))
        expectNoDifference(placement.frame, CGRect(x: 1700, y: 150, width: 800, height: 460))
    }

    @Test func gridRegionsCoverNormalizedUnitSquareAndPreserveInBounds() async {
        let gen = zip(Gen.int(in: 1...6), Gen.int(in: 1...6), Gen.int(in: 0...5), Gen.int(in: 0...5))
        await propertyCheck(
            input: gen,
            perform: { cols, rows, col, row in
                let region = WindowPlacement.gridRegion(columns: cols, rows: rows, column: col, row: row)
                #expect(CGRect(x: 0, y: 0, width: 1, height: 1).contains(region))
                #expect(region.width > 0 && region.height > 0)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func resolvedNormalizedRegionsAlwaysStayWithinBounds() async {
        let gen = zip(Gen.double(in: 0...0.6), Gen.double(in: 0...0.6), Gen.double(in: 0.1...0.4), Gen.double(in: 0.1...0.4))
        let bounds = CGRect(x: 100, y: 50, width: 1600, height: 900)
        await propertyCheck(
            input: gen,
            perform: { x, y, w, h in
                let rect = CGRect(x: x, y: y, width: w, height: h)
                let frame = WindowPlacement(.region(rect: rect), in: bounds.insetBy(dx: 8, dy: 8), padding: PaddingPolicy(windowGap: 6))?.frame
                expectNoDifference(frame.map(bounds.contains), true)
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [FILLING]

    @Test func fillSelectsAnUnobstructedChannel() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let obstacles = [CGRect(x: 0, y: 0, width: 600, height: 1080), CGRect(x: 1400, y: 0, width: 520, height: 1080)]
        let filled = try #require(WindowPlacement(.fill(avoiding: obstacles), in: screen))
        expectNoDifference(filled.frame, CGRect(x: 600, y: 0, width: 800, height: 1080))
    }

    @Test(arguments: 0..<64) func emptyFillMatchesAnIndependentIntegerGridOracle(mask: Int) {
        let bounds = CGRect(x: -2, y: 3, width: 10, height: 8)
        let available = [
            CGRect(x: -3, y: 2, width: 3, height: 6), CGRect(x: 4, y: 5, width: 5, height: 2), CGRect(x: 2, y: 9, width: 4, height: 3), CGRect(x: 0, y: 6, width: 2, height: 4),
            CGRect(x: 3, y: 3, width: 1, height: 4), CGRect(x: 9, y: 12, width: 2, height: 1)
        ]
        let obstacles = available.enumerated().compactMap { index, rect in mask & (1 << index) != 0 ? rect : nil }
        let minimumSize = CGSize(width: 2, height: 3)
        let frame = WindowPlacement(.fill(avoiding: obstacles), in: bounds, padding: PaddingPolicy(windowGap: 1), minimumSize: minimumSize)?.frame
        let expected = gridOracle(in: bounds, avoiding: obstacles.map { obstacle in obstacle.insetBy(dx: -1, dy: -1) })
        expectNoDifference(frame, expected)
        let reversedFrame = WindowPlacement(.fill(avoiding: Array(obstacles.reversed())), in: bounds, padding: PaddingPolicy(windowGap: 1), minimumSize: minimumSize)?.frame
        expectNoDifference(reversedFrame, expected)
    }

    private func gridOracle(in bounds: CGRect, avoiding obstacles: [CGRect]) -> CGRect? {
        let x = Int(bounds.minX)...Int(bounds.maxX)
        let y = Int(bounds.minY)...Int(bounds.maxY)
        let candidates: [CGRect] = x.flatMap { left in
            x.filter { $0 - left >= 2 }.flatMap { right in y.flatMap { top in y.filter { $0 - top >= 3 }.map { bottom in CGRect(x: left, y: top, width: right - left, height: bottom - top) } } }
        }
        return candidates.filter { rect in obstacles.allSatisfy { obstacle in rect.maxX <= obstacle.minX || obstacle.maxX <= rect.minX || rect.maxY <= obstacle.minY || obstacle.maxY <= rect.minY } }
            .max { lhs, rhs in lhs.width * lhs.height < rhs.width * rhs.height }
    }

    @Test func fillRejectsSubpointIntersectionAndBreaksTiesByLeadingCoordinate() throws {
        let bounds = CGRect(x: -10, y: 0, width: 20, height: 12)
        let obstacle = CGRect(x: -0.125, y: 0, width: 0.25, height: 12)
        let result = try #require(WindowPlacement(.fill(avoiding: [obstacle]), in: bounds, minimumSize: .zero))
        expectNoDifference(result.frame, CGRect(x: -10, y: 0, width: 9.875, height: 12))
    }

    @Test func emptyDisplayStillRequiresMinimumSizeForFill() {
        let bounds = CGRect(x: -10, y: 0, width: 20, height: 12)
        expectNoDifference(WindowPlacement(.fill(avoiding: []), in: bounds, minimumSize: CGSize(width: 21, height: 1)), nil)
    }

    // --- [RESIZING]

    @Test func legacyLeadingResizeShrinksFromTheLeadingEdge() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftPinned = CGRect(x: 0, y: 0, width: 600, height: 1080)
        let shrunkLeading = try #require(WindowPlacement(.resize(edge: .left, delta: -50, pinThreshold: 10), in: screen, current: leftPinned))
        expectNoDifference(shrunkLeading.frame, CGRect(x: 50, y: 0, width: 550, height: 1080))
    }

    @Test func cornerResizeMovesBothSelectedEdges() throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let current = CGRect(x: 100, y: 140, width: 300, height: 180)
        let resized = try #require(WindowPlacement(.resize(edges: [.left, .down], delta: CGVector(dx: -30, dy: 50)), in: bounds, current: current))
        expectNoDifference(resized.frame, CGRect(x: 70, y: 140, width: 330, height: 230))
    }

    @Test func tilesGridWithConstrainedMinMaxSpansAndResizesSharedBorderCooperatively() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let tiled = WindowArrangement.tile(columns: 2).frames(
            of: [(id: 1, frame: .zero, minSize: CGSize(width: 500, height: 200), maxSize: nil), (id: 2, frame: .zero, minSize: CGSize(width: 200, height: 200), maxSize: nil)], in: bounds)
        expectNoDifference(tiled[1]?.width, 600)
        expectNoDifference(tiled[2]?.width, 600)

        let resized = tiled.resizingCooperatively(1, to: CGRect(x: 0, y: 0, width: 750, height: 800), in: bounds)
        expectNoDifference(resized[1]?.maxX, 750)
        expectNoDifference(resized[2]?.minX, 750)
        expectNoDifference(resized[2]?.width, 450)
    }

    // --- [SNAPPING]

    @Test func detectsSquareThirdsAndSuppressesEdgeSnapWhenCrossingMonitorSeam() throws {
        let square = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)))
        let snapped = try #require(EdgeSnap(at: CGPoint(x: 1, y: 500), on: square))
        expectNoDifference(snapped.region, WindowPlacement.gridRegion(columns: 3))

        let rightNeighbor = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1000, y: 0, width: 1000, height: 1000)))
        let suppressed = EdgeSnap(at: CGPoint(x: 999, y: 500), on: square, among: [rightNeighbor], velocity: CGVector(dx: 700, dy: 0))
        expectNoDifference(suppressed, nil)
    }

    @Test func fastCursorDoesNotCrossASeamOutsideTheSharedDisplaySpan() throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)))
        let neighbor = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1000, y: 1500, width: 1000, height: 1000)))
        let snapped = try #require(EdgeSnap(at: CGPoint(x: 999, y: 500), on: target, among: [neighbor], velocity: CGVector(dx: 700, dy: 0)))
        expectNoDifference(snapped.region, WindowPlacement.gridRegion(columns: 3, column: 2))
    }

    @Test func retainedThirdHysteresisUsesInjectedPolicy() throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)))
        let prior = try #require(EdgeSnap(at: CGPoint(x: 1, y: 500), on: target))
        let policy = EdgeSnap.Policy(retainedCenterHysteresis: 0.40...0.64)
        let retained = try #require(EdgeSnap(at: CGPoint(x: 1, y: 630), on: target, previous: prior, policy: policy))
        expectNoDifference(retained.region, prior.region)
        let opposite = try #require(EdgeSnap(at: CGPoint(x: 999, y: 630), on: target, previous: prior, policy: policy))
        expectNoDifference(opposite.region, WindowPlacement.gridRegion(columns: 2, column: 1))
        let fresh = try #require(EdgeSnap(at: CGPoint(x: 1, y: 630), on: target, policy: policy))
        expectNoDifference(fresh.region, WindowPlacement.gridRegion(columns: 2))
    }

    @Test func snapModesDoNotCompeteAtThePhysicalEdge() throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)))
        let cursor = CGPoint(x: 600, y: 1)
        let traditional = try #require(EdgeSnap(at: cursor, on: target, mode: .edgeAndCorner))
        expectNoDifference(traditional.region, WindowPlacement.gridRegion())
        let compound = try #require(EdgeSnap(at: cursor, on: target, mode: .areas(EdgeSnap.Area.halvesAndThirds)))
        expectNoDifference(compound.frame, CGRect(x: 400, y: 0, width: 400, height: 800))
        expectNoDifference(EdgeSnap(at: cursor, on: target, mode: .areas([])), nil)
        expectNoDifference(EdgeSnap(at: cursor, on: target, mode: .zones), nil)
    }

    @Test(arguments: [
        (EdgeSnap.Area.grid(columns: 4), CGPoint(x: 750, y: 1), CGRect(x: 600, y: 0, width: 300, height: 800)),
        (EdgeSnap.Area.grid(columns: 3, rows: 2), CGPoint(x: 600, y: 1), CGRect(x: 400, y: 0, width: 400, height: 400)),
        (EdgeSnap.Area.grid(columns: 4, rows: 2), CGPoint(x: 750, y: 799), CGRect(x: 600, y: 400, width: 300, height: 400))
    ]) func compoundCatalogsSnapToTheirGridCell(areas: [EdgeSnap.Area], cursor: CGPoint, expected: CGRect) throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)))
        let snap = try #require(EdgeSnap(at: cursor, on: target, mode: .areas(areas)))
        expectNoDifference(snap.frame, expected)
    }
}
