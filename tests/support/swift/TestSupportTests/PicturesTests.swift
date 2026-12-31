internal import Fixtures
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct PicturesTests {
    private let expected = Raster<SIMD4<UInt8>>(width: 5, height: 3) { x, y in SIMD4(UInt8(10 * x), UInt8(20 * y), 0, 255) }

    private func moved(by distance: UInt8) -> Raster<SIMD4<UInt8>> { Raster(width: 5, height: 3) { x, y in expected[x, y] &+ (x == 3 && y == 2 ? SIMD4(0, 0, distance, 0) : .zero) } }

    @Test func aTexelAtTheToleranceMatches() throws { try moved(by: 4).expect(matches: expected, within: 4) }

    @Test func aTexelPastTheToleranceIsNamed() throws {
        let location = #Testing::sourceLocation
        let pixel = SIMD4<UInt8>(30, 40, 5, 255)
        let reference = SIMD4<UInt8>(30, 40, 0, 255)
        try withKnownIssue {
            try moved(by: 5).expect(matches: expected, within: 4, sourceLocation: location)
        } matching: { issue in
            switch issue.kind {
            case .unconditional: issue.sourceLocation == location && issue.comments == ["Picture: 1 of 15 texels are more than 4 off, first (3, 2) with \(pixel) for \(reference)"]
            default: false
            }
        }
    }

    @Test(arguments: [(3, 3), (5, 4)]) func aSizeMismatchStopsAtTheCaller(width: Int, height: Int) {
        let location = #Testing::sourceLocation
        let actual = Raster<SIMD4<UInt8>>(width: width, height: height) { _, _ in .zero }
        withKnownIssue {
            #expect(throws: ExpectationFailedError.self) { try actual.expect(matches: expected, sourceLocation: location) }
        } matching: { issue in
            switch issue.kind {
            case .expectationFailed(let failure): failure.isRequired && failure.sourceLocation == location && issue.comments == ["Picture"]
            default: false
            }
        }
    }
}
