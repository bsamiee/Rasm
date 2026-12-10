internal import CoreGraphics
internal import CustomDump
internal import PropertyBased
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ZoneAndTilingTests {
    @Test
    func computesGridMultiZoneSpanAndOverlappingZoneSelectionAlgorithms() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let grid = ZoneLayout(
            name: "SixGrid",
            kind: .grid(
                GridZoneModel(
                    rows: 2,
                    columns: 3,
                    rowsPercents: [0.5, 0.5],
                    columnsPercents: [0.25, 0.5, 0.25],
                    cellChildMap: [[0, 1, 2], [3, 4, 5]],
                    showSpacing: false,
                    spacing: 0,
                )
            ),
            sensitivityRadius: 10,
            showSpacing: false,
            spacing: 0,
        )
        let spanned = grid.combinedZoneRange(from: 0, to: 4, in: bounds)
        expectNoDifference(spanned, [0, 1, 3, 4])
        expectNoDifference(grid.combinedZonesRect(spanned, in: bounds), CGRect(x: 0, y: 0, width: 900, height: 900))

        let secondBounds = CGRect(x: 1200, y: 0, width: 1200, height: 900)
        let crossMonitor = ZoneLayout.combinedZonesRect(
            across: [(layout: grid, bounds: bounds, indices: [2]), (layout: grid, bounds: secondBounds, indices: [0])]
        )
        expectNoDifference(crossMonitor, CGRect(x: 900, y: 0, width: 600, height: 450))

        let canvas = ZoneLayout(
            name: "Overlap",
            kind: .canvas(
                CanvasZoneModel(
                    referenceSize: CGSize(width: 1000, height: 1000),
                    zones: [
                        CGRect(x: 0, y: 0, width: 800, height: 800),
                        CGRect(x: 100, y: 100, width: 300, height: 300),
                    ],
                    sensitivityRadius: 0,
                )
            ),
            sensitivityRadius: 0,
            overlappingAlgorithm: .smallest,
        )
        expectNoDifference(canvas.selectZone(at: CGPoint(x: 200, y: 200), in: CGRect(x: 0, y: 0, width: 1000, height: 1000)), 1)
    }

    @Test
    func balancesBinaryTreeSplitsAndClassifiesFiveDropZones() {
        let tree = TilingNode<Int>.split(
            axis: .horizontal,
            ratio: 0.5,
            first: .split(axis: .horizontal, ratio: 0.5, first: .leaf(members: [1], mruOrder: [1], activeIndex: 0), second: .leaf(members: [2], mruOrder: [2], activeIndex: 0)),
            second: .leaf(members: [3], mruOrder: [3], activeIndex: 0),
        )
        let balanced = tree.balanced()
        let frames = balanced.resolveFrames(in: CGRect(x: 0, y: 0, width: 900, height: 600))
        expectNoDifference(frames[1]?.width, 300)
        expectNoDifference(frames[2]?.width, 300)
        expectNoDifference(frames[3]?.width, 300)

        let tileRect = CGRect(x: 0, y: 0, width: 400, height: 400)
        expectNoDifference(TilingWorkspace<Int>.dropZone(at: CGPoint(x: 200, y: 200), in: tileRect), .centerSwap)
        expectNoDifference(TilingWorkspace<Int>.dropZone(at: CGPoint(x: 200, y: 20), in: tileRect), .split(edge: .minY))
        expectNoDifference(TilingWorkspace<Int>.dropZone(at: CGPoint(x: 380, y: 200), in: tileRect), .split(edge: .maxX))
        expectNoDifference(TilingWorkspace<Int>.dropZone(at: CGPoint(x: 200, y: 380), in: tileRect), .split(edge: .maxY))
        expectNoDifference(TilingWorkspace<Int>.dropZone(at: CGPoint(x: 20, y: 200), in: tileRect), .split(edge: .minX))

        let workspace = TilingWorkspace<Int>()
            .inserting(1)
            .inserting(2, beside: 1, axis: .horizontal)
            .inserting(3, beside: 2, axis: .vertical)
        expectNoDifference(workspace.neighbor(of: 1, direction: .right, in: CGRect(x: 0, y: 0, width: 1200, height: 800)), 2)
        let swapped = workspace.moving(1, direction: .right, in: CGRect(x: 0, y: 0, width: 1200, height: 800))
        expectNoDifference(swapped.neighbor(of: 2, direction: .right, in: CGRect(x: 0, y: 0, width: 1200, height: 800)), 1)
        let flattened = workspace.flattening(style: .tabbed)
        expectNoDifference(flattened.root?.windowIDs, [1, 2, 3])
        let trimmed = workspace.removing(2)
        expectNoDifference(trimmed.root?.windowIDs, [1, 3])
    }

    @Test
    func treeNormalizationIsIdempotentAndCapsLeafMembersAt32() async {
        await propertyCheck(input: Gen.int(in: 1...40)) { count in
            let members = Array(1...count)
            let node = TilingNode<Int>.container(
                style: .tiles,
                weights: [1.0],
                children: [.leaf(members: members, mruOrder: [], activeIndex: count + 5)],
                activeIndex: 0,
            )
            let once = node.normalized()
            let twice = once?.normalized()
            expectNoDifference(once, twice)
            expectNoDifference(once?.windowIDs, Array(members.prefix(maxLeafMembers)))
        }
    }
}
