internal import Fixtures
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct PicturesTests {
    private let expected = Raster<SIMD4<UInt8>>(width: 5, height: 3) { x, y in SIMD4(UInt8(10 * x), UInt8(20 * y), 0, 255) }

    private func moved(by distance: UInt8) -> Raster<SIMD4<UInt8>> { Raster(width: 5, height: 3) { x, y in expected[x, y] &+ (x == 3 && y == 2 ? SIMD4(0, 0, distance, 0) : .zero) } }

    @Test func aTexelAtTheToleranceMatches() throws { try moved(by: 4).expect(matches: expected, within: 4) }

    @Test func aTexelPastTheToleranceIsNamed() throws {
        try withKnownIssue {
            try moved(by: 5).expect(matches: expected, within: 4)
        } matching: { issue in
            issue.comments.contains { comment in comment.rawValue.contains("1 of 15 texels are more than 4 off, first (3, 2)") }
        }
    }
}
