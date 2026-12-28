internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct FieldImageEffectTests {
    private static let masks: [(width: Int, height: Int, seeds: [Int])] = [(1, 1, []), (1, 1, [0]), (3, 2, []), (3, 2, [5]), (5, 3, [1, 11])]
    private static let formats: [MTLPixelFormat] = [.r8Unorm, .rgba32Float]

    @Test(arguments: Self.masks, Self.formats) func aDistanceFieldStatesHowFarEachPixelIsFromTheOtherSide(_ mask: (width: Int, height: Int, seeds: [Int]), _ format: MTLPixelFormat) async throws {
        let device = try GPU.current.device
        let shape = Raster(width: mask.width, height: mask.height) { x, y in mask.seeds.contains(y * mask.width + x) }
        let source =
            try format == .r8Unorm
            ? device.texture(.r8, mask.width, mask.height) { x, y in shape[x, y] ? UInt8.max : 0 }
            : device.texture(.rgba32, mask.width, mask.height) { x, y in shape[x, y] ? SIMD4<Float>(0, 0, 0, 1) : SIMD4<Float>(1, 0, 0, 0.5) }
        let drawn = try await FieldImageEffect.signedDistance().drawn(over: source, as: .rgba32)
        let expected = shape.signedDistances.map { distance in SIMD4(distance, max(0, distance), max(0, -distance), 1) }
        expectNoDifference(drawn.snapped(to: expected, within: 0.002), expected)
    }
}
