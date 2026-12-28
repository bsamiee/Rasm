internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Imaging
internal import Rendering
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func picture(_ areas: [(SIMD4<UInt8>, Int)]) throws -> CIImage {
    let pixels = areas.flatMap { color, count in repeatElement(color, count: count) }
    return CIImage(cgImage: try Raster(width: pixels.count, height: 1, values: pixels).image())
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ImagePaletteTests {
    private static let clear = SIMD4<UInt8>.zero
    private static let gray = SIMD4<UInt8>(128, 128, 128, 255)
    private static let red = SIMD4<UInt8>(255, 0, 0, 255)
    private static let nearlyRed = SIMD4<UInt8>(253, 0, 0, 255)
    private static let blue = SIMD4<UInt8>(0, 0, 255, 255)

    private let context = CIContext(options: [.useSoftwareRenderer: true])

    @Test func aColorWeighsTheShareOfWhatIsNotClear() async throws {
        let palette = try #require(try await ImagePalette.extract(from: picture([(Self.blue, 4), (Self.clear, 16), (Self.red, 12)]), context: context))
        expectNoDifference(palette.swatches.map(\.weight), [0.75, 0.25])
        let colors = [SIMD3<Float>(1, 0, 0), SIMD3(0, 0, 1)]
        expectNoDifference(zip(palette.swatches, colors).map { swatch, color in swatch.linearRGB.snapped(to: color, within: 0.01) }, colors)
    }

    @Test func accentsAreVividAndTellApart() async throws {
        let areas = [(Self.clear, 4), (Self.gray, 16), (Self.red, 8), (Self.nearlyRed, 6), (Self.blue, 2)]
        let palette = try #require(try await ImagePalette.extract(from: picture(areas), context: context))
        let chosen: [ImagePalette.Swatch?] = [palette.dominant, palette.accent, palette.secondaryAccent]
        expectNoDifference(chosen.map { swatch in swatch.map { swatch in (swatch.weight * 32).rounded() } }, [16, 8, 2])
    }

    @Test(arguments: [true, false]) func aTranslucentColorIsNotDarkenedByItsAlpha(premultiplies: Bool) async throws {
        let context = CIContext(options: [.useSoftwareRenderer: true, .outputPremultiplied: premultiplies])
        let palette = try #require(try await ImagePalette.extract(from: picture([(SIMD4(0, 128, 0, 128), 8)]), context: context))
        expectNoDifference(palette.dominant.linearRGB.snapped(to: SIMD3(0, 1, 0), within: 0.03), SIMD3(0, 1, 0))
    }

    @Test(arguments: [(1, 1...1), (3, 2...3)]) func aPictureOfManyColorsIsReducedToTheNumberAskedFor(count: Int, kept: ClosedRange<Int>) async throws {
        let shades = stride(from: UInt8.min, to: .max, by: 8).map { (shade: UInt8) -> (SIMD4<UInt8>, Int) in (SIMD4(shade, .max - shade, 40, .max), 2) }
        let palette = try #require(try await ImagePalette.extract(from: picture(shades), count: count, context: context))
        #expect(kept.contains(palette.swatches.count))
        #expect(abs(palette.swatches.reduce(0) { sum, swatch in sum + swatch.weight } - 1) < 0.01)
    }

    @Test func aPictureThatShowsNothingHasNoPalette() async throws {
        let clear = try await ImagePalette.extract(from: picture([(Self.clear, 4)]), context: context)
        expectNoDifference(clear, nil)
        let empty = try await ImagePalette.extract(from: CIImage.empty(), context: context)
        expectNoDifference(empty, nil)
        await #expect(throws: RenderingError.unmet(.region)) { _ = try await ImagePalette.extract(from: CIImage(color: .red), context: context) }
    }
}
