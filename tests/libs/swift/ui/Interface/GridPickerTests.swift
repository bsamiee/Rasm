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

    @Test func theOpenOneOfTwoTilesWithATagIsChosen() {
        let slots = GridSlots([(1, true), (1, false), (2, false)], columns: 3)
        expectNoDifference(slots.index(of: 1), 1)
        expectNoDifference(Array(slots.offered), [1, 2])
    }
}
