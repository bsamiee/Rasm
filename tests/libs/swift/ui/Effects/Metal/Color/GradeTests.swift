internal import CoreGraphics
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GradeTests {
    private static let capacity = Int(imaging_color_program_limit.steps.rawValue)
    private let context = EffectContext(destination: .extendedLinearSRGB)

    @Test func aMeasuredGradePreservesTheStepPastItsFirstDraw() async throws {
        let grade = Grade(following: 1) { stops, frame in frame.bounds.width == 1 ? [.range()] : Array(repeating: .range(), count: Self.capacity) + [.exposure(stops: Float(stops))] }
        let source = try GPU.current.device.texture(.rgba32, 5, 3) { _, _ in SIMD4(0.25, 0.25, 0.25, 1) }
        let frame = EffectFrame(covering: source, context: context)
        #expect(grade.draws(in: frame).count == 2)
        #expect(grade.draw(in: frame).refusals.map(\.reason) == [.unfit])
        let picture = try await grade.drawn(over: source, as: .rgba32, context: context)
        let expected = Raster<SIMD4<Float>>(width: source.width, height: source.height) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        try picture.expect(matches: expected, within: 1e-4)
    }

    @Test func aMixerTakesEachChannelFromTheOnesItsRowNames() async throws {
        let source = try GPU.current.device.texture(.rgba32, 1, 1) { _, _ in SIMD4(0.125, 0.25, 0.5, 1) }
        let turn = Grade([.mixer(red: SIMD3(0, 1, 0), green: SIMD3(0, 0, 1), blue: SIMD3(1, 0, 0), offset: SIMD3(0, 0, 0.25))])
        let drawn = try await turn.drawn(over: source, as: .rgba32, context: context)
        let expected = SIMD4<Float>(0.25, 0.5, 0.375, 1)
        #expect(drawn[0, 0].snapped(to: expected, within: 1e-4) == expected)
    }

    @Test(arguments: [(1, 0.5), (0.5, 0.3125)] as [(Double, Float)]) func aGradeTooLongForOneDrawIsMixedWithItsSourceOnce(mix: Double, level: Float) async throws {
        let source = try GPU.current.device.texture(.rgba32, 1, 1) { _, _ in SIMD4(0.125, 0.125, 0.125, 1) }
        let grade = Grade([.exposure(stops: 1)] + Array(repeating: .exposure(stops: 0), count: Self.capacity - 1) + [.exposure(stops: 1)])
        #expect(grade.draws(in: EffectFrame(covering: source, context: context)).count == 2)
        let drawn = try await grade.limited(mix: mix, space: .sceneLinear()).drawn(over: source, as: .rgba32, context: context)
        let expected = SIMD4<Float>(level, level, level, 1)
        #expect(drawn[0, 0].snapped(to: expected, within: 1e-4) == expected)
    }
}
