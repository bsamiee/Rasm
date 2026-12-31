internal import Fixtures
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct PicturesTests {
    private let expected = Raster<SIMD4<UInt8>>(width: 5, height: 3) { x, y in SIMD4(UInt8(10 * x), UInt8(20 * y), 0, 255) }

    private func moved(by distance: UInt8) -> Raster<SIMD4<UInt8>> { Raster(width: 5, height: 3) { x, y in expected[x, y] &+ (x == 3 && y == 2 ? SIMD4(0, 0, distance, 0) : .zero) } }

    @Test func aTexelAtTheToleranceMatches() throws { try moved(by: 4).expect(matches: expected, within: 4) }

    @Test func halfPrecisionIncludesTheAlphaBoundaryAndExtendedRange() throws {
        let paper = Raster<SIMD4<Float16>>(width: 1, height: 1, values: [SIMD4(-1, 2, 4, 0.5)])
        try paper.map { $0 + SIMD4(0.125, -0.125, 0, 0.125) }.expect(matches: paper, within: 0.125)
    }

    @Test(arguments: [Float.nan, .infinity, -.infinity, Float(0.625).nextUp].map(\.bitPattern)) func theFirstUnclampedFailureIncludesAlpha(_ bits: UInt32) throws {
        let alpha = Float(bitPattern: bits)
        let paper = Raster<SIMD4<Float>>(width: 2, height: 2) { _, _ in SIMD4(-2, 5, 1, 0.5) }
        let actual = Raster<SIMD4<Float>>(width: 2, height: 2) { x, y in (x, y) == (1, 1) ? SIMD4(-2, 5, 1, alpha) : paper[x, y] }
        let location = #Testing::sourceLocation
        try withKnownIssue {
            try actual.expect(matches: paper, within: 0.125, sourceLocation: location)
        } matching: { issue in
            issue.sourceLocation == location && issue.comments.contains { $0.rawValue.contains("first (1, 1) with \(actual[1, 1])") }
        }
    }

    @Test func aTexelPastTheToleranceIsNamed() throws {
        let location = #Testing::sourceLocation
        let pixel = SIMD4<UInt8>(30, 40, 5, 255)
        let reference = SIMD4<UInt8>(30, 40, 0, 255)
        try withKnownIssue {
            try moved(by: 5).expect(matches: expected, within: 4, sourceLocation: location)
        } matching: { issue in
            switch issue.kind {
            case .unconditional:
                issue.sourceLocation == location && issue.comments.contains { comment in comment.rawValue.contains("1 of 15") && comment.rawValue.contains("(3, 2) with \(pixel) for \(reference)") }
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
