internal import CustomDump
internal import Imaging
internal import Rendering
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ConvolutionTests {
    @Test(arguments: [3, 5]) func aFilterTakesOneWeightForEachOfItsPlaces(count: Int) {
        #expect(throws: RenderingError.unmet(.parameters)) { try ImageCorrelation.Filter(size: SIMD2(2, 2), weights: Array(repeating: 1, count: count)) }
    }

    @Test func aTurnedFilterSwapsItsAxesAndItsAnchor() throws {
        let filter = try ImageCorrelation.Filter(size: SIMD2(3, 2), weights: [1, 2, 3, 4, 5, 6], first: SIMD2(-1, 0))
        expectNoDifference(filter.transposed, try ImageCorrelation.Filter(size: SIMD2(2, 3), weights: [1, 4, 2, 5, 3, 6], first: SIMD2(0, -1)))
        expectNoDifference(filter.transposed.transposed, filter)
    }
}
