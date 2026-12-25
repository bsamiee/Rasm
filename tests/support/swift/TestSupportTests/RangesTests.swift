internal import Fixtures
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RangesTests {
    @Test func integersOutsideStopAtTheEndsOfTheirType() {
        #expect((1...256).valuesOutside == [0, 257, .min, .max])
        #expect((UInt8.min...7).valuesOutside == [255, 8, 255])
        #expect((UInt8.min ... .max).valuesOutside == [])
    }

    @Test func numbersOutsideHoldTheNearestTheLargestAndNone() {
        let outside = (Float.zero...1).valuesOutside
        let expected: [Float] = [-0x1p-149, 0x1.000002p0, -0x1.fffffep127, 0x1.fffffep127, -.infinity, .infinity, .nan]
        #expect(outside.map(\.bitPattern) == expected.map(\.bitPattern))
    }
}
