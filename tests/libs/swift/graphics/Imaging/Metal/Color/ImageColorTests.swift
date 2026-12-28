internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageColorTests {
    private func graded(_ pixels: [SIMD3<Float>], by steps: ColorStep..., showing expected: [SIMD3<Float>], sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let source = try device.texture(.rgba32, pixels.count, 1) { x, _ in SIMD4(pixels[x], 1) }
        let output = try device.output(.rgba32, pixels.count, 1)
        _ = try await renderer.run(ImageColorProgram(steps.map { step throws(RenderingError) in try ImageColorStep(step, on: device) }, using: renderer, alpha: .straight).passes(from: source, into: output))
        let picture = Raster(width: expected.count, height: 1, values: expected.map { color in SIMD4(color, 1) })
        expectNoDifference(try output.raster(.rgba32).snapped(to: picture, within: 1e-4), picture, sourceLocation: sourceLocation)
    }

    @Test func eachStepOfAProgramReadsItsOwnNumbersAndTheColorTheStepBeforeItLeft() async throws {
        try await graded(
            [SIMD3(0.125, 0.5, 0.25)], by: .cdl(offset: SIMD3(repeating: 0.25), in: .light), .range(gain: 2),
            .cdl(slope: SIMD3(repeating: 0.5), offset: SIMD3(repeating: 0.125), in: .light), showing: [SIMD3(0.5, 0.875, 0.625)])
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

    @Test(.temporaryFolder) func aGradeBakedToAFileShowsColorsBeyondSRGBAsItsStepsDo() async throws {
        let turn = ColorStep.mixer(red: SIMD3(0, 1, 0), green: SIMD3(0, 0, 1), blue: SIMD3(1, 0, 0))
        let file = try TemporaryFolder.current.url.appending(path: "turn.cube")
        try await ColorCube(baking: [turn], size: 17, using: Renderer.shared(for: GPU.current.device)).write(to: file)
        try await graded([SIMD3(-0.02, 0.5, 1), SIMD3(1.2, -0.03, 0.25)], by: .cube(ColorCube(contentsOf: file)), showing: [SIMD3(0.5, 1, -0.02), SIMD3(-0.03, 0.25, 1.2)])
    }

    @Test func aMatchBakedIntoACubeShowsThePictureOfItsPlan() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let scene = try device.texture(.rgba32, 32, 32) { x, y in SIMD4(0.1 + Float(x) / 40, 0.1 + Float(y) / 40, 0.3, 1) }
        let still = try device.texture(.rgba32, 32, 32) { x, y in SIMD4(0.2 + Float(x) / 50, 0.05 + Float(y) / 40, 0.4, 1) }
        let (planned, looked) = (try device.output(.rgba32, 32, 32), try device.output(.rgba32, 32, 32))
        let match = ColorMatch(regions: [.init(references: [.init(picture: still)])])
        _ = try await renderer.run([.plan(match.plan(of: scene, into: planned))])
        let cube = try await match.cube(matching: scene, using: renderer)
        _ = try await renderer.run(ImageColorProgram([ImageColorStep(.cube(cube), on: device)], using: renderer, alpha: .straight).passes(from: scene, into: looked))
        let picture = try planned.raster(.rgba32)
        expectNoDifference(try looked.raster(.rgba32).snapped(to: picture, within: 0.01), picture)
    }

    @Test func aSigmoidCurveKeepsMiddleGrayAndShowsBlackAtItsFloor() async throws {
        try await graded(
            [SIMD3(repeating: 0.18), .zero], by: .tone(.sigmoid(contrast: 1.5, black: 0.002)),
            showing: [SIMD3(repeating: 0.18), SIMD3(repeating: 0.002)])
    }
}
