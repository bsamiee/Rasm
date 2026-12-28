internal import Color
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GradeTests {
    private static let across = Field.ramp(from: .zero, to: SIMD3(1, 0, 0))

    private func expect(_ grade: Grade, of source: [SIMD3<Float>], shows expected: [SIMD3<Float>], sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        let picture = try GPU.current.device.texture(.rgba32, source.count, 1) { x, _ in SIMD4(source[x], 1) }
        let drawn = try await grade.drawn(over: picture, as: .rgba32, context: EffectContext(destination: .extendedLinearSRGB))
        let shown = Raster(width: expected.count, height: 1, values: expected.map { color in SIMD4(color, 1) })
        expectNoDifference(drawn.snapped(to: shown, within: 1e-4), shown, sourceLocation: sourceLocation)
    }

    @Test func aMixerTakesEachChannelFromTheOnesItsRowNames() async throws {
        let turn = Grade([.mixer(red: SIMD3(0, 1, 0), green: SIMD3(0, 0, 1), blue: SIMD3(1, 0, 0), offset: SIMD3(0, 0, 0.25))])
        try await expect(turn, of: [SIMD3(0.125, 0.25, 0.5)], shows: [SIMD3(0.25, 0.5, 0.375)])
    }

    @Test func halfOfAMaskGivesOneOfTwoStops() async throws {
        let stops = Following(Self.across, at: [.init(0, 0), .init(1, 2)], blend: .linear)
        let grade = Grade([.mixer(offset: SIMD3(repeating: 0.125)), .exposure(stops: 0, .varying(\.stops, following: stops))])
        try await expect(grade, of: Array(repeating: SIMD3(repeating: 0.125), count: 3), shows: [1 / 6, 0.5, 5 / 6].map { share in SIMD3(repeating: 0.25 * exp2(2 * share)) })
    }

    @Test func aStepLimitedToAFieldMixesItsOwnResultInLightAndLeavesTheOthersWhole() async throws {
        let grade = Grade([.exposure(stops: 1).limited(to: Following(Self.across)), .exposure(stops: 1)])
        try await expect(grade, of: Array(repeating: SIMD3(repeating: 0.25), count: 2), shows: [SIMD3(repeating: 0.5 * 1.25), SIMD3(repeating: 0.5 * 1.75)])
    }

    @Test func aStepKeyedByColorActsOnThatColorAlone() async throws {
        let (red, blue) = (SIMD3<Float>(0.5, 0.05, 0.05), SIMD3<Float>(0.05, 0.05, 0.5))
        let picked = PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(blue))
        let grade = Grade([.exposure(stops: 1).limited(to: Following(.canvas.keyed(near: picked, hue: 0.2)))])
        try await expect(grade, of: [red, blue], shows: [red, 2 * blue])
    }

    @Test func contrastSpreadsStopsAboutMiddleGrayAndNeutralZonesChangeNothing() async throws {
        let (gray, halfAStopUp) = (SIMD3<Float>(repeating: 0.18), SIMD3<Float>(repeating: 0.18 * Float(2).squareRoot()))
        var zones = imaging_tone_zones.linear
        try await expect(Grade([.zones(zones)]), of: [gray, halfAStopUp], shows: [gray, halfAStopUp])
        zones.contrast = 1.5
        let toe: Float = 0.000_157_85
        let steep: Float = 1 / (1.8125 - 0.8125 * 1.5)
        try await expect(Grade([.zones(zones)]), of: [gray, halfAStopUp], shows: [gray, SIMD3(repeating: (0.18 - toe) * pow((halfAStopUp.x - toe) / (0.18 - toe), steep) + toe)])
    }

    @Test func aGradeOfMoreStepsThanOneDrawHoldsAppliesThemAll() async throws {
        let grade = Grade((0..<96).map { _ in .exposure(stops: 1 / 32) })
        try await expect(grade, of: [SIMD3(0.125, 0.0625, 0.03125)], shows: [SIMD3(1, 0.5, 0.25)])
    }
}
