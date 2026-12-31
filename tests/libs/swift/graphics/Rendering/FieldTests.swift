internal import CustomDump
internal import ShadingLayout
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct FieldTests {
    @Test(arguments: [(3..<5, 3, [3, 2, 4]), (0..<0, nil, [0, 0, 0]), (0..<4, 0, [0, 4, 1])] as [(Range<Int>, Int?, [UInt32])]) func aPictureIsReadFromTheLanesAndTheWeightItStates(
        lanes: Range<Int>, weight: Int?, stored: [UInt32]
    ) {
        let field = Field.picture(.content, lanes: lanes, weight: weight)
        let record = unsafe field.record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: field_picture.self) }
        #expect(field.refusals.isEmpty)
        let read = unsafe [record.first, record.lanes, record.weight]
        expectNoDifference(read, stored)
    }

    @Test(
        arguments: [
            (.min ..< .max, nil, "field_picture.first"), (-1..<1, nil, "field_picture.first"), (0..<5, nil, "field_picture.lanes"), (0..<4, -1, "field_picture.weight"),
            (0..<4, .max, "field_picture.weight")
        ] as [(Range<Int>, Int?, String)]) func aLaneNoPictureHoldsIsRefusedAtItsMember(lanes: Range<Int>, weight: Int?, place: String)
    { expectNoDifference(Field.picture(.content, lanes: lanes, weight: weight).refusals.map(\.place), [place]) }
}
