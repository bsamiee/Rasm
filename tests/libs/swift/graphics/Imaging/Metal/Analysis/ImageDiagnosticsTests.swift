internal import CustomDump
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageDiagnosticsTests {
    @Test func morePixelsAreCountedThanAFloatHolds() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let side = (1 << ((Float.significandBitCount + 1) / 2)) + 1
        let image = try device.output(.r8, side, side)
        [UInt8](repeating: 0, count: side * side).withUnsafeBytes { bytes in
            unsafe image.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: side)
        }
        let counts = try device.output(.rgba32UInt, 1, 1)
        _ = try await renderer.run(ImageScope.histogram(from: image, into: counts, binsPerStop: 1))
        expectNoDifference(try counts.raster(.rgba32UInt)[0, 0], SIMD4(repeating: UInt32(side * side)))
    }
}
