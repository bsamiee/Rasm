internal import CustomDump
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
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
}
