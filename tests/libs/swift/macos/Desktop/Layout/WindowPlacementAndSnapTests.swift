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
        let placement = try #require(WindowPlacement.resolve(.region(rect: region), in: screen))
        let frameMatches: Bool = placement.frame == target
        try #require(frameMatches)
        let accepted = try #require(placement.frame(accepting: size))
        expectNoDifference(accepted, CGRect(origin: origin, size: size))
    }

    @Test func alignedPlacementUsesTheRequestedAnchorPoint() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let aligned = try #require(WindowPlacement.resolve(.aligned(size: CGSize(width: 200, height: 100), at: CGPoint(x: 100, y: 200), alignment: CGPoint(x: 0.5, y: 1.0)), in: screen))
        expectNoDifference(aligned.frame, CGRect(x: 0, y: 100, width: 200, height: 100))
    }

    @Test func standardReasonableSizeHonorsBothRatioAndWidthLimit() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let reasonable = try #require(WindowPlacement.resolve(.reasonableSize, in: screen))
        expectNoDifference(reasonable.frame.size, CGSize(width: 1025, height: 648))
    }

    private static let reasonableSizeCases: [((ratio: Double, maximum: CGSize), CGRect)] = [
        ((ratio: 0.5, maximum: CGSize(width: 300, height: 400)), CGRect(x: 270, y: 190, width: 300, height: 300)),
        ((ratio: 0.4, maximum: CGSize(width: 500, height: 200)), CGRect(x: 260, y: 240, width: 320, height: 200))
    ]

    @Test(arguments: Self.reasonableSizeCases) func reasonableSizeUsesInjectedPolicy(policy: (ratio: Double, maximum: CGSize), expected: CGRect) throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let reasonable = try #require(WindowPlacement.resolve(.reasonableSize, in: bounds, reasonableSize: policy))
        expectNoDifference(reasonable.frame, expected)
    }

    @Test func axisMaximizeAppliesHalfGapAtBothSelectedAxisEdges() throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let current = CGRect(x: 100, y: 140, width: 300, height: 180)
        let maximized = try #require(WindowPlacement.resolve(.maximizeAxis(axis: .horizontal), in: bounds, currentFrame: current, padding: PaddingPolicy(windowGap: 20)))
        expectNoDifference(maximized.frame, CGRect(x: 30, y: 140, width: 780, height: 180))
    }

    @Test(arguments: [(true, CGRect(x: 270, y: 250, width: 300, height: 180)), (false, CGRect(x: 280, y: 260, width: 280, height: 160))]) func centeringHonorsInnerGapPolicy(
        skipGap: Bool, expected: CGRect
    ) throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let current = CGRect(x: 100, y: 140, width: 300, height: 180)
        let centered = try #require(
            WindowPlacement.resolve(
                .custom(placement: CustomPlacement(positionMode: .anchor(anchor: .center))), in: bounds, currentFrame: current, padding: PaddingPolicy(windowGap: 20, skipInnerGapForCentering: skipGap)
            ))
        expectNoDifference(centered.frame, expected)
    }

    @Test func proportionalPlacementUsesBothInsetDisplayFrames() throws {
        let source = CGRect(x: 100, y: 20, width: 800, height: 720)
        let target = CGRect(x: 1300, y: -80, width: 1600, height: 920)
        let current = CGRect(x: 300, y: 200, width: 400, height: 360)
        let placement = try #require(WindowPlacement.resolve(.proportional(from: source, to: target), in: target, currentFrame: current))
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
                let frame = WindowPlacement.resolve(.region(rect: rect), in: bounds.insetBy(dx: 8, dy: 8), padding: PaddingPolicy(windowGap: 6))?.frame
                expectNoDifference(frame.map(bounds.contains), true)
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [FILLING]

    @Test func fillSelectsAnUnobstructedChannel() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let obstacles = [CGRect(x: 0, y: 0, width: 600, height: 1080), CGRect(x: 1400, y: 0, width: 520, height: 1080)]
        let filled = try #require(WindowPlacement.resolve(.fill(avoiding: obstacles), in: screen))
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
        let frame = WindowPlacement.resolve(.fill(avoiding: obstacles), in: bounds, padding: PaddingPolicy(windowGap: 1), minimumSize: minimumSize)?.frame
        let expected = gridOracle(in: bounds, avoiding: obstacles.map { obstacle in obstacle.insetBy(dx: -1, dy: -1) })
        expectNoDifference(frame, expected)
        let reversedFrame = WindowPlacement.resolve(.fill(avoiding: Array(obstacles.reversed())), in: bounds, padding: PaddingPolicy(windowGap: 1), minimumSize: minimumSize)?.frame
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
        let result = try #require(WindowPlacement.resolve(.fill(avoiding: [obstacle]), in: bounds, minimumSize: .zero))
        expectNoDifference(result.frame, CGRect(x: -10, y: 0, width: 9.875, height: 12))
    }

    @Test func emptyDisplayStillRequiresMinimumSizeForFill() {
        let bounds = CGRect(x: -10, y: 0, width: 20, height: 12)
        expectNoDifference(WindowPlacement.resolve(.fill(avoiding: []), in: bounds, minimumSize: CGSize(width: 21, height: 1)), nil)
    }

    // --- [RESIZING]

    @Test func legacyLeadingResizeShrinksFromTheLeadingEdge() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftPinned = CGRect(x: 0, y: 0, width: 600, height: 1080)
        let shrunkLeading = try #require(WindowPlacement.resolve(.resize(edge: .left, delta: -50, pinThreshold: 10), in: screen, currentFrame: leftPinned))
        expectNoDifference(shrunkLeading.frame, CGRect(x: 50, y: 0, width: 550, height: 1080))
    }

    @Test func cornerResizeMovesBothSelectedEdges() throws {
        let bounds = CGRect(x: 20, y: 40, width: 800, height: 600)
        let current = CGRect(x: 100, y: 140, width: 300, height: 180)
        let resized = try #require(WindowPlacement.resolve(.resize(edges: [.left, .down], delta: CGVector(dx: -30, dy: 50), pinThreshold: 0), in: bounds, currentFrame: current))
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
        let snapped = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1, y: 500), on: square))
        expectNoDifference(snapped.action, .region(rect: WindowPlacement.leftThird))

        let rightNeighbor = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1000, y: 0, width: 1000, height: 1000)))
        let suppressed = EdgeSnapState.resolve(cursor: CGPoint(x: 999, y: 500), on: square, velocity: CGVector(dx: 700, dy: 0), otherDisplays: [rightNeighbor])
        expectNoDifference(suppressed, nil)
    }

    @Test func fastCursorDoesNotCrossASeamOutsideTheSharedDisplaySpan() throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)))
        let neighbor = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1000, y: 1500, width: 1000, height: 1000)))
        let snapped = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 999, y: 500), on: target, velocity: CGVector(dx: 700, dy: 0), otherDisplays: [neighbor]))
        expectNoDifference(snapped.action, .region(rect: WindowPlacement.rightThird))
    }

    @Test func retainedThirdHysteresisUsesInjectedPolicy() throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)))
        let prior = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1, y: 500), on: target))
        let policy = EdgeSnapPolicy(retainedCenterHysteresis: 0.40...0.64)
        let retained = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1, y: 630), on: target, previous: prior, policy: policy))
        expectNoDifference(retained.action, prior.action)
        let opposite = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 999, y: 630), on: target, previous: prior, policy: policy))
        expectNoDifference(opposite.action, .region(rect: WindowPlacement.rightHalf))
        let fresh = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1, y: 630), on: target, policy: policy))
        expectNoDifference(fresh.action, .region(rect: WindowPlacement.leftHalf))
    }

    @Test func snapModesDoNotCompeteAtThePhysicalEdge() throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)))
        let cursor = CGPoint(x: 600, y: 1)
        let traditional = try #require(EdgeSnapState.resolve(cursor: cursor, on: target, mode: .edgeAndCorner))
        expectNoDifference(traditional.action, .region(rect: WindowPlacement.maximize))
        let compound = try #require(EdgeSnapState.resolve(cursor: cursor, on: target, mode: .compoundGrid(areas: CompoundSnapArea.halvesAndThirds)))
        expectNoDifference(compound.previewFrame, CGRect(x: 400, y: 0, width: 400, height: 800))
        expectNoDifference(EdgeSnapState.resolve(cursor: cursor, on: target, mode: .compoundGrid(areas: [])), nil)
        expectNoDifference(EdgeSnapState.resolve(cursor: cursor, on: target, mode: .zones), nil)
    }

    @Test(arguments: [
        (CompoundSnapArea.fourths, CGPoint(x: 750, y: 1), CGRect(x: 600, y: 0, width: 300, height: 800)),
        (CompoundSnapArea.sixths, CGPoint(x: 600, y: 1), CGRect(x: 400, y: 0, width: 400, height: 400)),
        (CompoundSnapArea.eighths, CGPoint(x: 750, y: 799), CGRect(x: 600, y: 400, width: 300, height: 400))
    ]) func compoundCatalogsSnapToTheirGridCell(areas: [CompoundSnapArea], cursor: CGPoint, expected: CGRect) throws {
        let target = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)))
        let snap = try #require(EdgeSnapState.resolve(cursor: cursor, on: target, mode: .compoundGrid(areas: areas)))
        expectNoDifference(snap.previewFrame, expected)
    }
}
