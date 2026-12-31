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
        let image = try device.texture(.r8, Raster(width: side, height: side, values: Array(repeating: 0, count: side * side)))
        let pixels = imaging_measured(.channels)
        var drawing = imaging_scope_drawing()
        drawing.scope = try .histogram(of: pixels, bins: 1, perStop: 1)
        let counts = try device.buffer(copying: SIMD4<UInt32>.zero)
        let measurement = PictureMeasurement(rows: [pixels], scopes: [.init(drawing: drawing)])
        _ = try await Renderer.shared(for: device).run([.plan(measurement.plan(of: image, writing: [.tallies: .buffer(counts)]))])
        expectNoDifference(try counts.values(SIMD4<UInt32>.self, count: 1), [SIMD4(repeating: UInt32(side * side))])
    }
}
