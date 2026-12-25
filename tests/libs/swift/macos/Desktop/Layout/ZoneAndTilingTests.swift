internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import PropertyBased
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ZoneAndTilingTests {
    private static let nested = TilingWorkspace<Int>().inserting(1).inserting(2, beside: 1, axis: .horizontal, ratio: 0.25).inserting(3, beside: 2, axis: .vertical)

    @Test func computesGridMultiZoneSpanAndOverlappingZoneSelectionAlgorithms() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let grid = ZoneLayout(
            name: "SixGrid", kind: .grid(GridZoneModel(rowsPercents: [0.5, 0.5], columnsPercents: [0.25, 0.5, 0.25], cellChildMap: [[0, 1, 2], [3, 4, 5]])), sensitivityRadius: 10, showSpacing: false,
            spacing: 0)
        let spanned = grid.combinedZoneRange(from: 0, to: 4, in: bounds)
        expectNoDifference(spanned, [0, 1, 3, 4])
        expectNoDifference(grid.combinedZonesRect(spanned, in: bounds), CGRect(x: 0, y: 0, width: 900, height: 900))

        let secondBounds = CGRect(x: 1200, y: 0, width: 1200, height: 900)
        let crossMonitor = ZoneLayout.combinedZonesRect(across: [(layout: grid, bounds: bounds, indices: [2]), (layout: grid, bounds: secondBounds, indices: [0])])
        expectNoDifference(crossMonitor, CGRect(x: 900, y: 0, width: 600, height: 450))

        let canvas = ZoneLayout(
            name: "Overlap",
            kind: .canvas(CanvasZoneModel(referenceSize: CGSize(width: 1000, height: 1000), zones: [CGRect(x: 0, y: 0, width: 800, height: 800), CGRect(x: 100, y: 100, width: 300, height: 300)])),
            sensitivityRadius: 0, overlappingAlgorithm: .smallest)
        expectNoDifference(canvas.selectZone(at: CGPoint(x: 200, y: 200), in: CGRect(x: 0, y: 0, width: 1000, height: 1000)), 1)
    }

    @Test(arguments: [
        (CGPoint(x: 200, y: 200), DropZone.centerSwap), (CGPoint(x: 200, y: 101), .centerSwap), (CGPoint(x: 200, y: 99), .split(edge: .up)), (CGPoint(x: 301, y: 200), .split(edge: .right)),
        (CGPoint(x: 200, y: 301), .split(edge: .down)), (CGPoint(x: 99, y: 200), .split(edge: .left))
    ]) func dropZonesMeetAtTheEdgeOfTheCenter(point: CGPoint, expected: DropZone) { expectNoDifference(DropZone(at: point, in: CGRect(x: 0, y: 0, width: 400, height: 400)), expected) }

    @Test func balancingNestedSplitsGivesEveryWindowTheSameWidth() {
        let leaf = { (id: Int) in TilingNode.stack(TileStack([id])) }
        let workspace = TilingWorkspace(root: .split(axis: .horizontal, first: .split(axis: .horizontal, first: leaf(1), second: leaf(2)), second: leaf(3)))
        let widths = workspace.balancing().root?.frames(in: CGRect(x: 0, y: 0, width: 900, height: 600)).mapValues { frame in frame.width.rounded() }
        expectNoDifference(widths, [1: 300, 2: 300, 3: 300])
    }

    @Test func aWindowSwappedIntoASplitTradesPlacesWithTheWindowInUseThere() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let (places, swapped) = (Self.nested.root?.frames(in: bounds), Self.nested.swapping(1, toward: .right).root?.frames(in: bounds))
        expectNoDifference([1, 2, 3].map { id in swapped?[id] }, [3, 2, 1].map { id in places?[id] })
    }

    @Test func flatteningSharesOneRowAmongAllWindowsAndKeepsTheFocus() {
        let flat = Self.nested.focusing(2).flattening()
        expectNoDifference(
            flat.root?.frames(in: CGRect(x: 0, y: 0, width: 1200, height: 800)),
            [1: CGRect(x: 0, y: 0, width: 400, height: 800), 2: CGRect(x: 400, y: 0, width: 400, height: 800), 3: CGRect(x: 800, y: 0, width: 400, height: 800)])
        expectNoDifference(flat.root?.activeWindow, 2)
    }

    @Test func treeNormalizationIsIdempotentAndCapsStacksAtTheirLimit() async {
        await propertyCheck(
            input: Gen.int(in: 1...40),
            perform: { count in
                let workspace = TilingWorkspace(root: .container(.init(.styled(.tiles), children: [.init(.stack(TileStack(1...count)))], activeIndex: count + 5)))
                expectNoDifference(workspace.root?.retaining(), workspace.root)
                expectNoDifference(workspace.root?.windowIDs, Array((1...count).prefix(workspace.stackLimit)))
            }, sourceLocation: #Testing::sourceLocation)
    }
}
