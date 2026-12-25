internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import PropertyBased
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ZoneSpacingTests {
    private static let area = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    private static let wideTop = GridZoneModel(rowsPercents: [0.5, 0.5], columnsPercents: [0.5, 0.5], cellChildMap: [[0, 0], [1, 2]])

    private func rects(_ kind: ZoneLayoutKind) -> [CGRect] {
        ZoneLayout(name: "Zones", kind: kind, showSpacing: false).resolvedZoneRects(in: Self.area).map { rect in rect.pixelAligned(scale: 1_000) }
    }

    private func expectWhole(_ zones: [CGRect], line: UInt = #line, column: UInt = #column) {
        let overlapping = zones.indices.flatMap { first in
            zones.indices.dropFirst(first + 1).filter { second in
                let shared = zones[first].intersection(zones[second])
                return shared.width * shared.height > 0.01
            }.map { second in [first, second] }
        }
        let covered = zones.reduce(CGFloat(0)) { total, zone in total + zone.width * zone.height }
        expectNoDifference(overlapping, [], line: line, column: column)
        expectNoDifference(zones.filter { zone in !Self.area.insetBy(dx: -0.001, dy: -0.001).contains(zone) }, [], line: line, column: column)
        expectNoDifference(covered.rounded(), Self.area.width * Self.area.height, line: line, column: column)
    }

    // --- [SPACING]

    @Test func layoutSpacingOverridesEveryGeometryAndLegacyDefaultsRemainUsable() {
        let bounds = CGRect(x: 100, y: 200, width: 600, height: 400)
        let grid = GridZoneModel(rowsPercents: [1], columnsPercents: [0.5, 0.5], cellChildMap: [[0, 1]])
        let canvas = CanvasZoneModel(referenceSize: bounds.size, zones: [CGRect(x: 0, y: 0, width: 300, height: 400), CGRect(x: 300, y: 0, width: 300, height: 400)])
        let fullRects = [CGRect(x: 100, y: 200, width: 300, height: 400), CGRect(x: 400, y: 200, width: 300, height: 400)]
        [ZoneLayoutKind.grid(grid), .canvas(canvas), .columns(count: 2)].forEach { kind in
            expectNoDifference(ZoneLayout(name: "No gap", kind: kind, showSpacing: false, spacing: 99).resolvedZoneRects(in: bounds), fullRects)
        }

        let customGrid = ZoneLayout(name: "Gap", kind: .grid(grid), spacing: 20)
        expectNoDifference(customGrid.resolvedZoneRects(in: bounds), [CGRect(x: 120, y: 220, width: 270, height: 360), CGRect(x: 410, y: 220, width: 270, height: 360)])
        let legacyColumns = ZoneLayout(name: "Legacy", kind: .columns(count: 2), spacing: 20)
        expectNoDifference(legacyColumns.resolvedZoneRects(in: bounds), customGrid.resolvedZoneRects(in: bounds))
        let customCanvas = ZoneLayout(name: "Canvas", kind: .canvas(canvas), spacing: 20)
        expectNoDifference(customCanvas.resolvedZoneRects(in: bounds), [CGRect(x: 110, y: 210, width: 280, height: 380), CGRect(x: 410, y: 210, width: 280, height: 380)])
    }

    // --- [PRIORITY]

    @Test(arguments: 1...30) func aPriorityGridOfAnyCountCoversTheWholeAreaOnce(count: Int) {
        let zones = rects(.priorityGrid(count: count))
        expectNoDifference(zones.count, count)
        expectWhole(zones)
    }

    @Test(arguments: 3...11) func noZoneOfAPriorityGridIsLargerThanTheOneWithPriority(count: Int) {
        let areas = rects(.priorityGrid(count: count)).map { zone in zone.width * zone.height }
        expectNoDifference(areas.max(), areas[1])
    }

    // --- [FOCUS]

    @Test func focusCascadeUsesEqualSizedZonesAndConfiguredOffsets() {
        let bounds = CGRect(x: 30, y: 50, width: 1000, height: 800)
        let cascade = ZoneLayout(name: "Focus", kind: .focus(count: 4, offset: 40))
        expectNoDifference(
            cascade.resolvedZoneRects(in: bounds),
            [
                CGRect(x: 130, y: 150, width: 400, height: 320), CGRect(x: 170, y: 190, width: 400, height: 320), CGRect(x: 210, y: 230, width: 400, height: 320),
                CGRect(x: 250, y: 270, width: 400, height: 320)
            ])
    }

    // --- [EDITING]

    @Test func splittingAZoneMovesNoOtherAndMergingItsPartsReturnsIt() async {
        await propertyCheck(
            input: Gen.int(in: 1...12), Gen.int(in: 0...11), Gen.bool, Gen.int(in: 1...99),
            perform: { count, pick, isHorizontal, percent in
                let (grid, zone) = (GridZoneModel.priorityGrid(count: count), pick % count)
                let split = grid.splittingCell(zone, along: isHorizontal ? .horizontal : .vertical, fraction: Double(percent) / 100)
                let (before, after) = (rects(.grid(grid)), rects(.grid(split)))
                expectWhole(after)
                expectNoDifference(after.dropLast().enumerated().map { index, rect in index == zone ? rect.union(after.last ?? .null).pixelAligned(scale: 1_000) : rect }, before)
                expectNoDifference(rects(.grid(split.mergingZones([zone, count]))), before)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            ([1, 2], [CGRect(x: 0, y: 0, width: 1000, height: 500), CGRect(x: 0, y: 500, width: 1000, height: 500)]), ([0, 1, 2], [CGRect(x: 0, y: 0, width: 1000, height: 1000)]),
            ([0, 1], [CGRect(x: 0, y: 0, width: 1000, height: 500), CGRect(x: 0, y: 500, width: 500, height: 500), CGRect(x: 500, y: 500, width: 500, height: 500)])
        ] as [([Int], [CGRect])]) func onlyZonesThatFormARectangleMerge(zones: [Int], expected: [CGRect])
    { expectNoDifference(rects(.grid(Self.wideTop.mergingZones(zones))), expected) }

    @Test func aMovedDividerResizesTheZonesOnItsTwoSides() {
        expectNoDifference(
            rects(.grid(Self.wideTop.movingDivider(along: .horizontal, dividerIndex: 0, normalizedPosition: 0.75))),
            [CGRect(x: 0, y: 0, width: 1000, height: 500), CGRect(x: 0, y: 500, width: 750, height: 500), CGRect(x: 750, y: 500, width: 250, height: 500)])
    }

    @Test func noPlaceOfADividerClosesAZoneOrOpensAHole() async {
        await propertyCheck(
            input: Gen.int(in: 2...12), Gen.bool, Gen.int(in: 0...3), Gen.int(in: -50...150),
            perform: { count, isHorizontal, divider, percent in
                let grid = GridZoneModel.priorityGrid(count: count)
                let moved = rects(.grid(grid.movingDivider(along: isHorizontal ? .horizontal : .vertical, dividerIndex: divider, normalizedPosition: Double(percent) / 100)))
                expectNoDifference(moved.count { zone in !zone.isEmpty }, count)
                expectWhole(moved)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: 2...12) func aDeletedZoneLeavesItsPlaceFreeAndTheOthersWhereTheyAre(count: Int) {
        let grid = GridZoneModel.priorityGrid(count: count)
        (0..<count).forEach { zone in
            let remaining = rects(.grid(grid)).enumerated().filter { index, _ in index != zone }.map(\.element)
            expectNoDifference(rects(.grid(grid.deletingZone(zone))), remaining)
        }
    }

    // --- [LIMITS]

    @Test func excessiveSpacingPreservesZoneIndicesAndSparseIDsCanBeSplitWithoutOverflow() {
        let grid = GridZoneModel(rowsPercents: [1], columnsPercents: [0.1, 0.9], cellChildMap: [[0, 1]])
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let layout = ZoneLayout(name: "Oversized spacing", kind: .grid(grid), spacing: 200)
        let rects = layout.resolvedZoneRects(in: bounds)
        expectNoDifference(rects.count, 2)
        expectNoDifference(rects[0].width, 0)
        expectNoDifference(layout.zones(at: CGPoint(x: 250, y: 100), in: bounds, sensitivityRadius: 0), [1])

        let sparse = GridZoneModel(rowsPercents: [1], columnsPercents: [1], cellChildMap: [[Int.max]])
        let split = sparse.splittingCell(0, along: .horizontal, fraction: 0.5)
        expectNoDifference(
            ZoneLayout(name: "Sparse split", kind: .grid(split), showSpacing: false).resolvedZoneRects(in: bounds),
            [CGRect(x: 0, y: 0, width: 200, height: 200), CGRect(x: 200, y: 0, width: 200, height: 200)])
    }
}
