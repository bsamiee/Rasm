internal import CustomDump
internal import Metal
internal import Rendering
internal import ShadingLayout
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct PictureWindowsTests {
    @Test func windowsDrawEachPixelOnceWithTheirMarginInsideThePicture() throws {
        let windows = try PictureWindows(over: SIMD2(9, 5), reading: .init(margin: SIMD2(1, 1)), side: 6).windows()
        let drawn = windows.flatMap { window in
            (0..<window.shown.size.height).flatMap { y in (0..<window.shown.size.width).map { x in SIMD2(window.place.x + x, window.place.y + y) } }
        }
        #expect(drawn.count == 45 && Set(drawn).count == 45)
        let corner = try #require(windows.first { window in window.place.x == 8 && window.place.y == 4 })
        expectNoDifference([SIMD2(Int(corner.origin.x), Int(corner.origin.y)), corner.size, SIMD2(corner.shown.origin.x, corner.shown.origin.y)], [SIMD2(7, 3), SIMD2(2, 2), SIMD2(1, 1)])
        let half = corner.halved(1)
        expectNoDifference([SIMD2(Int(half.origin.x), Int(half.origin.y)), half.size], [SIMD2(3, 1), SIMD2(2, 2)])
    }

    @Test func passesReadTogetherAddTheirMarginsAndShareAStep() {
        let (first, second) = (PictureWindows.Reach(margin: SIMD2(1, 2), step: 4), PictureWindows.Reach(margin: SIMD2(3, 1), step: 6))
        expectNoDifference(first + second, PictureWindows.Reach(margin: SIMD2(4, 3), step: 12))
        expectNoDifference(first + .whole, .whole)
    }

    @Test func aPictureSmallEnoughIsDrawnWholeWithoutAskingWhatItReads() throws {
        let windows = try PictureWindows(dividing: SIMD2(9, 5), above: 45, side: 6) { () throws(RenderingError) in throw .unmet(.region) }
        #expect(windows.isWhole)
        #expect(throws: RenderingError.unmet(.region)) { try PictureWindows(dividing: SIMD2(9, 5), above: 44, side: 6) { () throws(RenderingError) in throw .unmet(.region) } }
    }
}
