internal import CustomDump
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageColorTests {
    private func graded(_ pixels: [SIMD3<Float>], by step: ColorStep, showing expected: [SIMD3<Float>], sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let source = try device.texture(.rgba32, pixels.count, 1) { x, _ in SIMD4(pixels[x], 1) }
        let output = try device.output(.rgba32, pixels.count, 1)
        _ = try await renderer.run(ImageColorProgram([ImageColorStep(step)], on: device, alpha: .straight).passes(from: source, into: output))
        let picture = Raster(width: expected.count, height: 1, values: expected.map { color in SIMD4(color, 1) })
        expectNoDifference(try output.raster(.rgba32).snapped(to: picture, within: 1e-4), picture, sourceLocation: sourceLocation)
    }

    @Test func theLimitsTheACESReferenceGamutCompressorPublishesLandOnTheGamutBoundary() async throws {
        try await graded(
            [SIMD3(-0.147, 1, 1), SIMD3(1, -0.264, 1), SIMD3(1, 1, -0.312), SIMD3(0.5, 1, 0.75)], by: ColorStep(Gamut_compression_parameters.standard),
            showing: [SIMD3(0, 1, 1), SIMD3(1, 0, 1), SIMD3(1, 1, 0), SIMD3(0.5, 1, 0.75)])
    }

    @Test func lightFollowsACEScctOnBothSidesOfItsKnee() async throws {
        try await graded(
            [SIMD3(0, 0.0078125, 0.004), SIMD3(0.18, 1, 0.03125)], by: .transfer(.acescct),
            showing: [SIMD3(0.072_905_5, 0.155_251_1, 0.115_066_5), SIMD3(0.413_588_4, 0.554_794_5, 0.269_406_4)])
    }

    @Test func codesOfSRGBGoStraightOnBelowZeroAsOtherHostsReadThem() async throws {
        let doubled = ColorStep(Range_parameters(gain: 2, offset: 0, low: -.infinity, high: .infinity), in: .display)
        try await graded([SIMD3(-0.02, 0.001, 0.214_041_1)], by: doubled, showing: [SIMD3(-0.04, 0.002, 1)])
    }

    @Test func aSigmoidCurveKeepsMiddleGrayAndShowsBlackAtItsFloor() async throws {
        try await graded(
            [SIMD3(repeating: 0.18), .zero], by: .tone(.sigmoid(contrast: 1.5, black: 0.002)),
            showing: [SIMD3(repeating: 0.18), SIMD3(repeating: 0.002)])
    }
}
