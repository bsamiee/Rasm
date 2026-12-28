internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct MeasurementTests {
    @Test func morePixelsAreCountedThanAFloatHolds() async throws {
        let device = try GPU.current.device
        let side = (1 << ((Float.significandBitCount + 1) / 2)) + 1
        let image = try device.output(.r8, side, side)
        [UInt8](repeating: 0, count: side * side).withUnsafeBytes { bytes in
            unsafe image.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: side)
        }
        let pixels = Imaging_measured(.channels, of: image)
        var drawing = imaging_scope_drawing()
        drawing.scope = .histogram(of: pixels, bins: 1, perStop: 1)
        let counts = try device.buffer(copying: SIMD4<UInt32>.zero)
        let measurement = PictureMeasurement(rows: [pixels], scope: .init(drawing: drawing))
        _ = try await Renderer.shared(for: device).run([.plan(measurement.plan(of: image, writing: [.tallies: .buffer(counts)]))])
        expectNoDifference(unsafe counts.contents().load(as: SIMD4<UInt32>.self), SIMD4(repeating: UInt32(side * side)))
    }

    @Test func aBitmapAnswersWithTheMeanTheRanksAndTheColorsOfItsPixels() async throws {
        let picture = Raster<SIMD4<UInt8>>(width: 8, height: 4) { x, _ in x < 6 ? SIMD4(0, 0, 0, 255) : SIMD4(255, 255, 255, 255) }
        let answers = try await RasterRevision(picture.image()).answers(using: Renderer.shared(for: GPU.current.device)) { pixels in
            PictureMeasurement(
                rows: [pixels], ranks: .init(shares: [0, 1]), palette: .init(count: 2, turns: 8, samples: 0, perceived: 1, gamut: rec709_gamut))
        }
        let reading = try #require(answers.readings.first)
        let quarter = SIMD3<Float>(repeating: 0.25)
        expectNoDifference(SIMD3(reading.mean.x, reading.mean.y, reading.mean.z).snapped(to: quarter, within: 0.01), quarter)
        expectNoDifference([reading.least.x, reading.greatest.x].map { level in level.rounded() }, [0, 1])
        expectNoDifference(answers.ranks.count, 2)
        expectNoDifference(answers.palette.map { color in (color.share * 4).rounded() }.sorted(), [1, 3])
    }
}
