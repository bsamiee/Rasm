internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct GridPickerTests {
    private let rows = [[1, 2, 3], [4, 5, 6], [7]]

    @Test(
        arguments: [
            (1, .right, [], 2), (1, .right, [2], 3), (2, .down, [5], 7), (1, .down, [4], 7), (3, .right, [], nil), (2, .right, [3], nil), (9, .down, [], 1), (9, .down, [1], 4), (1, .end, [7], 6),
            (7, .home, [1, 2], 3)
        ] as [(Int, RovingDelta, Set<Int>, Int?)]) func anArrowKeyPassesTilesNobodyCanChoose(current: Int, delta: RovingDelta, locked: Set<Int>, expected: Int?)
    { expectNoDifference(RovingFocus.step2D(in: rows, current: current, delta: delta, skipping: locked), expected) }
}
