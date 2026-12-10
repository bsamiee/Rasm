import CoreGraphics
import CustomDump
import PropertyBased
import Testing
import WindowLayout

// --- [CONSTANTS] -----------------------------------------------------------------------

private let acceptedRightThirdCases: [(CGSize, CGPoint)] = [
    (CGSize(width: 800, height: 1080), CGPoint(x: 1120, y: 0)),
    (CGSize(width: 640, height: 500), CGPoint(x: 1280, y: 0)),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct WindowPlacementAndSnapTests {
    @Test(arguments: acceptedRightThirdCases)
    func acceptedSnapSizePreservesTheTargetOriginExceptOnGrowingAxes(size: CGSize, origin: CGPoint) throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let target = CGRect(x: 1280, y: 0, width: 640, height: 1080)
        let region = CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1)
        let placement = try #require(WindowPlacement.resolve(.snapRegion(rect: region), in: screen))
        let frameMatches: Bool = placement.frame == target
        try #require(frameMatches)
        let accepted = try #require(placement.frame(accepting: size))
        expectNoDifference(accepted, CGRect(origin: origin, size: size))
    }

    @Test
    func resolvesReasonableSizeMacOSCenterAndExactLargestEmptyFill() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let reasonable = try #require(WindowPlacement.resolve(.reasonableSize, in: screen))
        expectNoDifference(reasonable.frame.size, CGSize(width: 1025, height: 648))

        let obstacles = [
            CGRect(x: 0, y: 0, width: 600, height: 1080),
            CGRect(x: 1400, y: 0, width: 520, height: 1080),
        ]
        let filled = try #require(WindowPlacement.resolve(.fill(avoiding: obstacles), in: screen))
        expectNoDifference(filled.frame, CGRect(x: 600, y: 0, width: 800, height: 1080))

        let aligned = try #require(
            WindowPlacement.resolve(
                .aligned(size: CGSize(width: 200, height: 100), at: CGPoint(x: 100, y: 200), alignment: CGPoint(x: 0.5, y: 1.0)),
                in: screen,
            )
        )
        expectNoDifference(aligned.frame, CGRect(x: 0, y: 100, width: 200, height: 100))

        let leftPinned = CGRect(x: 0, y: 0, width: 600, height: 1080)
        let shrunkLeading = try #require(
            WindowPlacement.resolve(
                .resize(edge: .leading, delta: -50, pinThreshold: 10),
                in: screen,
                currentFrame: leftPinned,
            )
        )
        expectNoDifference(shrunkLeading.frame, CGRect(x: 50, y: 0, width: 550, height: 1080))
    }

    @Test
    func gridRegionsCoverNormalizedUnitSquareAndPreserveInBounds() async {
        let gen = zip(Gen.int(in: 1...6), Gen.int(in: 1...6), Gen.int(in: 0...5), Gen.int(in: 0...5))
        await propertyCheck(input: gen) { cols, rows, col, row in
            let region = WindowPlacement.gridRegion(columns: cols, rows: rows, column: col, row: row)
            #expect(CGRect(x: 0, y: 0, width: 1, height: 1).contains(region))
            #expect(region.width > 0 && region.height > 0)
        }
    }

    @Test
    func tilesGridWithConstrainedMinMaxSpansAndResizesSharedBorderCooperatively() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let entries = [
            TileEntry(id: 1, minSize: CGSize(width: 500, height: 200)),
            TileEntry(id: 2, minSize: CGSize(width: 200, height: 200)),
        ]
        let tiled = GridTileSolver.tileColumns(entries, in: bounds, gap: 0)
        expectNoDifference(tiled[1]?.width, 600)
        expectNoDifference(tiled[2]?.width, 600)

        let resized = CooperativeResizeSolver.resize(
            anchorID: 1,
            to: CGRect(x: 0, y: 0, width: 750, height: 800),
            among: tiled,
            in: bounds,
        )
        expectNoDifference(resized[1]?.maxX, 750)
        expectNoDifference(resized[2]?.minX, 750)
        expectNoDifference(resized[2]?.width, 450)
    }

    @Test
    func detectsSquareThirdsAndSuppressesEdgeSnapWhenCrossingMonitorSeam() throws {
        let square = EdgeSnapState<DisplayID>.DisplayTarget(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let snapped = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1, y: 500), on: square))
        expectNoDifference(snapped.action, .snapRegion(rect: WindowPlacement.leftThird))

        let rightNeighbor = EdgeSnapState<DisplayID>.DisplayTarget(displayID: 2, bounds: CGRect(x: 1000, y: 0, width: 1000, height: 1000))
        let suppressed = EdgeSnapState.resolve(
            cursor: CGPoint(x: 999, y: 500),
            on: square,
            velocity: CGVector(dx: 700, dy: 0),
            otherDisplays: [rightNeighbor],
        )
        expectNoDifference(suppressed, nil)
    }

    @Test
    func resolvedNormalizedRegionsAlwaysStayWithinBounds() async {
        let gen = zip(
            Gen.double(in: 0...0.6),
            Gen.double(in: 0...0.6),
            Gen.double(in: 0.1...0.4),
            Gen.double(in: 0.1...0.4),
        )
        let bounds = CGRect(x: 100, y: 50, width: 1600, height: 900)
        await propertyCheck(input: gen) { x, y, w, h in
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let placement = WindowPlacement.resolve(.region(rect: rect), in: bounds, padding: PlacementPadding(outer: .uniform(8), windowGap: 6))
            #expect(placement != nil)
            if let placement {
                #expect(bounds.contains(placement.frame))
            }
        }
    }
}
