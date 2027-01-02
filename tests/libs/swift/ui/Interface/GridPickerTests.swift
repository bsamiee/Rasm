internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct GridPickerTests {
    private func grid(_ ids: [Int?], locked: Set<Int> = []) -> GridSlots<Int> { GridSlots(ids.map { id in (id, id.map(locked.contains) ?? false) }, columns: 3) }

    @Test(
        arguments: [
            (1, .right, [], 2), (1, .right, [2], 3), (2, .down, [5], 7), (1, .down, [4], 7), (3, .right, [], nil), (2, .right, [3], nil), (9, .down, [], 1), (9, .down, [1], 4), (1, .end, [7], 6),
            (7, .home, [1, 2], 3)
        ] as [(Int, RovingDelta, Set<Int>, Int?)]) func anArrowKeyPassesTilesNobodyCanChoose(current: Int, delta: RovingDelta, locked: Set<Int>, expected: Int?)
    { expectNoDifference(grid(Array(1...7), locked: locked).step(delta, from: current), expected) }

    @Test(arguments: [(3, .down, 6), (2, .down, nil), (4, .right, 6), (6, .left, 4)] as [(Int, RovingDelta, Int?)]) func aTileWithoutATagKeepsItsPlaceAndIsPassed(
        current: Int, delta: RovingDelta, expected: Int?
    ) { expectNoDifference(grid([1, 2, 3, 4, nil, 6]).step(delta, from: current), expected) }

    @Test(arguments: [(2, 3, 39, false), (3, 2, 40, true), (2, Int.max, 420, false), (1, 1, 12, true)] as [(Int, Int, CGFloat, Bool)]) func aGridSwitchesToFieldsBeforeMakingAnOversizedCollection(
        columns: Int, rows: Int, width: CGFloat, fits: Bool
    ) {
        let metrics = GridPickerMetrics(spacing: 2, padding: 1)
        #expect(metrics.fits(SIMD2(columns, rows), within: width, tile: 10, spacing: 4) == fits)
    }

    @Test func anEmptySelectionEntersAtAnOfferedTile() {
        let slots = grid([nil, 1, 2, 3], locked: [1])
        #expect(slots.step(.right, from: nil) == 2)
        #expect(slots.step(.up, from: nil) == 3)
        #expect(grid([nil]).step(.down, from: nil) == nil)
    }

    @Test func theOpenOneOfTwoTilesWithATagIsChosen() {
        let slots = GridSlots([(1, true), (1, false), (2, false)], columns: 3)
        expectNoDifference(slots.index(of: 1), 1)
        expectNoDifference(Array(slots.offered), [1, 2])
    }
}
