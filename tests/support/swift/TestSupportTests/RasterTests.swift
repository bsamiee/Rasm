internal import CustomDump
internal import Fixtures
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RasterTests {
    private let paper = Raster<SIMD4<UInt8>>(width: 512, height: 300) { _, _ in SIMD4(repeating: 200) }

    private func marked(by ink: UInt8 = 60, _ isMarked: (_ x: Int, _ y: Int) -> Bool) -> Raster<SIMD4<UInt8>> {
        Raster(width: paper.width, height: paper.height) { x, y in isMarked(x, y) ? SIMD4(200 - ink, 200, 200, 200) : paper[x, y] }
    }

    @Test(arguments: [(0, 0), (5, 9), (247, 130), (496, 284)]) func aMissingBoxFillsAQuarterOfItsPatch(left: Int, top: Int) {
        let drawn = marked { x, y in left..<(left + 16) ~= x && top..<(top + 16) ~= y }
        expectNoDifference(drawn.difference(from: paper, within: 12), RasterDifference(share: 256 / 153_600, densestPatch: 0.25))
    }

    @Test func scatteredNoiseIsNoDenserInAPatchThanInThePicture() {
        let noisy = marked { x, y in x.isMultiple(of: 8) && y.isMultiple(of: 4) }
        expectNoDifference(noisy.difference(from: paper, within: 12), RasterDifference(share: 1 / 32, densestPatch: 1 / 32))
    }

    @Test(arguments: [(12, 0), (13, 1)] as [(UInt8, Double)]) func aPixelCountsPastItsTolerance(ink: UInt8, share: Double) {
        expectNoDifference(marked(by: ink) { _, _ in true }.difference(from: paper, within: 12), RasterDifference(share: share, densestPatch: share))
    }

    @Test func aPictureSmallerThanOnePatchIsOnePatch() {
        let small = Raster<SIMD4<UInt8>>(width: 5, height: 4) { _, _ in .zero }
        let drawn = Raster<SIMD4<UInt8>>(width: 5, height: 4) { x, _ in x == 0 ? SIMD4(repeating: 255) : .zero }
        expectNoDifference(drawn.difference(from: small, within: 0), RasterDifference(share: 0.2, densestPatch: 0.2))
    }
}
