internal import Fixtures
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RangesTests {
    @Test func integersOutsideStopAtTheEndsOfTheirType() {
        let outside: [Int] = [.min, 0, 257, .max]
        let pastBytes: [UInt8] = [8, .max]
        #expect((1...256).valuesOutside == outside)
        #expect((UInt8.min...7).valuesOutside == pastBytes)
        #expect((UInt8.min ... .max).valuesOutside.isEmpty)
    }

    @Test func numbersOutsideHoldTheNearestTheLargestAndNone() {
        let outside = (Float.zero...1).valuesOutside
        let expected: [Float] = [-0x1p-149, 0x1.000002p0, -0x1.fffffep127, 0x1.fffffep127, -.infinity, .infinity, .nan]
        #expect(outside.map(\.bitPattern) == expected.map(\.bitPattern))
    }
}
