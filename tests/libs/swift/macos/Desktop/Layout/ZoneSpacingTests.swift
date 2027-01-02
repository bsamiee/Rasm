internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import PropertyBased
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [CGRect] {
    var totalArea: CGFloat { reduce(0) { area, frame in area + frame.width * frame.height } }

    func overlaps(where significant: (CGRect) -> Bool) -> [CGRect] {
        indices.flatMap { index in
            self[..<index].compactMap { other in
                let shared = other.intersection(self[index])
                return significant(shared) ? shared : nil
            }
        }
    }

    func expectToCover(_ bounds: CGRect, fileID: StaticString = #fileID, filePath: StaticString = #filePath, line: UInt = #line, column: UInt = #column) {
        let area = bounds.insetBy(dx: -0.001, dy: -0.001)
        expectNoDifference(overlaps { shared in shared.width * shared.height > 0.01 }, [], fileID: fileID, filePath: filePath, line: line, column: column)
        expectNoDifference(filter { !area.contains($0) }, [], fileID: fileID, filePath: filePath, line: line, column: column)
        expectNoDifference(totalArea.rounded(), bounds.width * bounds.height, fileID: fileID, filePath: filePath, line: line, column: column)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ZoneSpacingTests {
    private static let area = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    private static let wideTop = GridZoneModel(rowWeights: [0.5, 0.5], columnWeights: [0.5, 0.5], cellZones: [[0, 0], [1, 2]])

    private func rects(_ kind: ZoneLayoutKind) -> [CGRect] { ZoneLayout(name: "Zones", kind: kind, spacing: CGSize.zero).resolved(in: Self.area).rects.map { rect in rect.pixelAligned(scale: 1_000) } }

    // --- [SPACING]

    @Test func layoutSpacingRespectsCellAndCanvasBoundaries() {
        let bounds = CGRect(x: 100, y: 200, width: 600, height: 400)
        let grid = GridZoneModel(rowWeights: [1], columnWeights: [0.5, 0.5], cellZones: [[0, 1]])
        let (left, right) = bounds.divided(atDistance: bounds.width / 2, from: .minXEdge)
        let canvas = CanvasZoneModel(referenceSize: bounds.size, zones: [left, right].map { rect in rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY) })
        let inset = [CGRect(x: 120, y: 220, width: 270, height: 360), CGRect(x: 410, y: 220, width: 270, height: 360)]
        let canvasInset = [CGRect(x: 110, y: 210, width: 280, height: 380), CGRect(x: 410, y: 210, width: 280, height: 380)]
        let layouts: [(ZoneLayoutKind, [CGRect])] = [(.grid(grid), inset), (.columns(count: 2), inset), (.canvas(canvas), canvasInset)]
        layouts.forEach { kind, spaced in
            expectNoDifference(ZoneLayout(name: "Zones", kind: kind, spacing: CGSize.zero).resolved(in: bounds).rects, [left, right])
            expectNoDifference(ZoneLayout(name: "Zones", kind: kind, spacing: CGSize(width: 20, height: 20)).resolved(in: bounds).rects, spaced)
        }
    }

    // --- [PRIORITY]

    @Test(arguments: 1...30) func aPriorityGridOfAnyCountCoversTheWholeAreaOnce(count: Int) {
        let zones = rects(.priorityGrid(count: count))
        expectNoDifference(zones.count, count)
        zones.expectToCover(Self.area)
    }

    @Test(arguments: 3...11) func noZoneOfAPriorityGridIsLargerThanTheOneWithPriority(count: Int) {
        let areas = rects(.priorityGrid(count: count)).map { zone in zone.width * zone.height }
        expectNoDifference(areas.max(), areas[1])
    }

    // --- [FOCUS]

    @Test func focusCascadeUsesEqualSizedZonesAndConfiguredOffsets() {
        let bounds = CGRect(x: 30, y: 50, width: 1000, height: 800)
        let cascade = ZoneLayout(
            name: "Focus", kind: .focus(count: 4, cascade: .init(inset: CGSize(width: 100, height: 100), offset: CGVector(dx: 40, dy: 40), width: .fraction(ratio: 0.4), height: .fraction(ratio: 0.4)))
        )
        expectNoDifference(
            cascade.resolved(in: bounds).rects,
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
                after.expectToCover(Self.area)
                expectNoDifference(after.dropLast().enumerated().map { index, rect in index == zone ? rect.union(after.last ?? .null).pixelAligned(scale: 1_000) : rect }, before)
                expectNoDifference(rects(.grid(split.mergingZones([zone, count]).grid)), before)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            ([1, 2], [CGRect(x: 0, y: 0, width: 1000, height: 500), CGRect(x: 0, y: 500, width: 1000, height: 500)]), ([0, 1, 2], [CGRect(x: 0, y: 0, width: 1000, height: 1000)]),
            ([0, 1], [CGRect(x: 0, y: 0, width: 1000, height: 500), CGRect(x: 0, y: 500, width: 500, height: 500), CGRect(x: 500, y: 500, width: 500, height: 500)])
        ] as [([Int], [CGRect])]) func onlyZonesThatFormARectangleMerge(zones: [Int], expected: [CGRect])
    { expectNoDifference(rects(.grid(Self.wideTop.mergingZones(zones).grid)), expected) }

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
                moved.expectToCover(Self.area)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: 2...12) func aDeletedZoneLeavesItsPlaceFreeAndTheOthersWhereTheyAre(count: Int) {
        let grid = GridZoneModel.priorityGrid(count: count)
        let original = rects(.grid(grid))
        (0..<count).forEach { zone in
            let remaining = original.enumerated().compactMap { index, frame in index == zone ? nil : frame }
            expectNoDifference(rects(.grid(grid.deletingZone(zone))), remaining)
        }
    }

    // --- [LIMITS]

    @Test func excessiveSpacingPreservesZoneIndicesAndSparseIDsCanBeSplitWithoutOverflow() {
        let grid = GridZoneModel(rowWeights: [1], columnWeights: [0.1, 0.9], cellZones: [[0, 1]])
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let layout = ZoneLayout(name: "Oversized spacing", kind: .grid(grid), spacing: CGSize(width: 200, height: 15))
        let resolved = layout.resolved(in: bounds)
        expectNoDifference(resolved.rects.count, 2)
        expectNoDifference(resolved.rects[0].width, 0)
        expectNoDifference(resolved.zones(at: CGPoint(x: 250, y: 100), sensitivityRadius: CGSize.zero), [1])

        let sparse = GridZoneModel(rowWeights: [1], columnWeights: [1], cellZones: [[Int.max]])
        let split = sparse.splittingCell(0, along: .horizontal, fraction: 0.5)
        expectNoDifference(
            ZoneLayout(name: "Sparse split", kind: .grid(split), spacing: CGSize.zero).resolved(in: bounds).rects,
            [CGRect(x: 0, y: 0, width: 200, height: 200), CGRect(x: 200, y: 0, width: 200, height: 200)])
    }
}
