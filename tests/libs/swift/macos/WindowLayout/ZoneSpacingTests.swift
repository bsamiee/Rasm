internal import CoreGraphics
internal import CustomDump
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ZoneSpacingTests {
    @Test
    func layoutSpacingOverridesEveryGeometryAndLegacyDefaultsRemainUsable() {
        let bounds = CGRect(x: 100, y: 200, width: 600, height: 400)
        let grid = GridZoneModel(rows: 1, columns: 2, rowsPercents: [1], columnsPercents: [0.5, 0.5], cellChildMap: [[0, 1]])
        let canvas = CanvasZoneModel(
            referenceSize: bounds.size,
            zones: [CGRect(x: 0, y: 0, width: 300, height: 400), CGRect(x: 300, y: 0, width: 300, height: 400)],
            showSpacing: true,
            spacing: 40,
        )
        let fullRects = [CGRect(x: 100, y: 200, width: 300, height: 400), CGRect(x: 400, y: 200, width: 300, height: 400)]
        let cases: [ZoneLayoutKind] = [.grid(grid), .canvas(canvas), .columns(count: 2, spacing: 30)]
        for kind in cases {
            let layout = ZoneLayout(name: "No gap", kind: kind, showSpacing: false, spacing: 99)
            expectNoDifference(layout.resolvedZoneRects(in: bounds), fullRects)
        }

        let customGrid = ZoneLayout(name: "Gap", kind: .grid(grid), spacing: 20)
        expectNoDifference(
            customGrid.resolvedZoneRects(in: bounds),
            [
                CGRect(x: 120, y: 220, width: 270, height: 360),
                CGRect(x: 410, y: 220, width: 270, height: 360),
            ],
        )
        let legacyColumns = ZoneLayout(name: "Legacy", kind: .columns(count: 2, spacing: 20))
        expectNoDifference(legacyColumns.resolvedZoneRects(in: bounds), customGrid.resolvedZoneRects(in: bounds))
        let customCanvas = ZoneLayout(name: "Canvas", kind: .canvas(canvas), spacing: 20)
        expectNoDifference(
            customCanvas.resolvedZoneRects(in: bounds),
            [
                CGRect(x: 110, y: 210, width: 280, height: 380),
                CGRect(x: 410, y: 210, width: 280, height: 380),
            ],
        )
    }

    @Test
    func priorityGridMatchesCanonicalFiveAndElevenZoneTemplates() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let five = ZoneLayout(name: "Five", kind: .priorityGrid(count: 5), showSpacing: false)
        expectNoDifference(
            five.resolvedZoneRects(in: bounds),
            [
                CGRect(x: 0, y: 0, width: 250, height: 500),
                CGRect(x: 250, y: 0, width: 500, height: 1000),
                CGRect(x: 750, y: 0, width: 250, height: 500),
                CGRect(x: 0, y: 500, width: 250, height: 500),
                CGRect(x: 750, y: 500, width: 250, height: 500),
            ],
        )
        let eleven = ZoneLayout(name: "Eleven", kind: .priorityGrid(count: 11), showSpacing: false)
        let rects = eleven.resolvedZoneRects(in: bounds)
        let eps: CGFloat = 1e-6
        expectNoDifference(rects.count, 11)
        let rect1HeightDelta: CGFloat = abs(rects[1].height - 666.7)
        #expect(rect1HeightDelta < eps)
        expectNoDifference(rects[1].minX, 250)
        expectNoDifference(rects[1].minY, 0)
        expectNoDifference(rects[1].width, 250)
        let rect10MinYDelta: CGFloat = abs(rects[10].minY - 666.7)
        #expect(rect10MinYDelta < eps)
        let rect10HeightDelta: CGFloat = abs(rects[10].height - 333.3)
        #expect(rect10HeightDelta < eps)
        expectNoDifference(rects[10].minX, 750)
        expectNoDifference(rects[10].width, 250)

        let twelve = ZoneLayout(name: "Twelve", kind: .priorityGrid(count: 12), showSpacing: false)
        expectNoDifference(twelve.resolvedZoneRects(in: bounds).count, 12)
    }

    @Test
    func focusCascadeUsesEqualSizedZonesAndConfiguredOffsets() {
        let bounds = CGRect(x: 30, y: 50, width: 1000, height: 800)
        let cascade = ZoneLayout.focus(name: "Focus", count: 4, offset: 40)
        expectNoDifference(
            cascade.resolvedZoneRects(in: bounds),
            [
                CGRect(x: 130, y: 150, width: 400, height: 320),
                CGRect(x: 170, y: 190, width: 400, height: 320),
                CGRect(x: 210, y: 230, width: 400, height: 320),
                CGRect(x: 250, y: 270, width: 400, height: 320),
            ],
        )
    }

    @Test
    func gridEditingSplitsMergedCellsPreservesOtherZonesAndRejectsNonrectangularMerge() {
        let model = GridZoneModel(
            rows: 2,
            columns: 2,
            rowsPercents: [0.5, 0.5],
            columnsPercents: [0.5, 0.5],
            cellChildMap: [[0, 0], [1, 2]],
            showSpacing: false,
        )
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 400)
        let split = model.splittingCell(0, along: .horizontal, fraction: 0.25)
        let rects = ZoneLayout(name: "Split", kind: .grid(split)).resolvedZoneRects(in: bounds)
        expectNoDifference(
            rects,
            [
                CGRect(x: 0, y: 0, width: 200, height: 200),
                CGRect(x: 0, y: 200, width: 400, height: 200),
                CGRect(x: 400, y: 200, width: 400, height: 200),
                CGRect(x: 200, y: 0, width: 600, height: 200),
            ],
        )
        expectNoDifference(split.mergingZones([0, 2]), split)
        let merged = split.mergingZones([0, 3])
        expectNoDifference(
            ZoneLayout(name: "Merge", kind: .grid(merged)).resolvedZoneRects(in: bounds),
            [
                CGRect(x: 0, y: 0, width: 800, height: 200),
                CGRect(x: 0, y: 200, width: 400, height: 200),
                CGRect(x: 400, y: 200, width: 400, height: 200),
            ],
        )
        let moved = model.movingDivider(along: .horizontal, dividerIndex: 0, normalizedPosition: 0.75)
        expectNoDifference(
            ZoneLayout(name: "Move", kind: .grid(moved)).resolvedZoneRects(in: bounds)[1],
            CGRect(x: 0, y: 200, width: 600, height: 200),
        )
        let deleted = model.deletingZone(1)
        expectNoDifference(
            ZoneLayout(name: "Delete", kind: .grid(deleted)).resolvedZoneRects(in: bounds),
            [
                CGRect(x: 0, y: 0, width: 800, height: 200),
                CGRect(x: 400, y: 200, width: 400, height: 200),
            ],
        )
    }

    @Test
    func excessiveSpacingPreservesZoneIndicesAndSparseIDsCanBeSplitWithoutOverflow() {
        let grid = GridZoneModel(
            rows: 1,
            columns: 2,
            rowsPercents: [1],
            columnsPercents: [0.1, 0.9],
            cellChildMap: [[0, 1]],
        )
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let layout = ZoneLayout(name: "Oversized spacing", kind: .grid(grid), spacing: 200)
        let rects = layout.resolvedZoneRects(in: bounds)
        expectNoDifference(rects.count, 2)
        expectNoDifference(rects[0].width, 0)
        expectNoDifference(layout.zones(at: CGPoint(x: 250, y: 100), in: bounds, sensitivityRadius: 0), [1])

        let sparse = GridZoneModel(rows: 1, columns: 1, rowsPercents: [1], columnsPercents: [1], cellChildMap: [[Int.max]], showSpacing: false)
        let split = sparse.splittingCell(0, along: .horizontal, fraction: 0.5)
        expectNoDifference(
            ZoneLayout(name: "Sparse split", kind: .grid(split)).resolvedZoneRects(in: bounds),
            [
                CGRect(x: 0, y: 0, width: 200, height: 200),
                CGRect(x: 200, y: 0, width: 200, height: 200),
            ],
        )
    }
}
