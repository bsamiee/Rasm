internal import Color
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import Interface
internal import Rendering
internal import SwiftUI
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectContextTests {
    private static let palette = Palette.default.resolved(for: .light)

    private static func context(_ overrides: [SolvedColorScheme.Role: SIMD4<Float>]) -> EffectContext {
        EffectContext(theme: ThemeUniforms(palette: palette, overrides: overrides, cornerRadius: 4, hairlineWidth: 0.5, contrastScale: 1, pixelScale: 2), colorScheme: .light)
    }

    // --- [DECODING]

    @Test(arguments: [
        #"{"theme":"cornerRadius"}"#, #"{"theme":"hairlineWidth"}"#, #"{"theme":"contrastScale"}"#, #"{"theme":"pixelScale"}"#, #"{"theme":"missing"}"#, #"{"theme":7}"#, #"{"theme":true}"#,
        #"{"theme":null}"#, #"{"theme":["accent"]}"#, #"{"theme":{"name":"accent"}}"#, #"{"theme":"missing","mixed":["red","blue"],"share":0.25}"#, #"{"theme":7,"color":"red","opacity":0.5}"#,
        #"{"theme":null,"color":"red","opacity":0.5}"#, #"{"theme":"pixelScale","color":"red"}"#, #"{"theme":"accent","mixed":["red","blue"],"share":0.25}"#,
        #"{"theme":"accent","color":"red","opacity":0.5}"#
    ]) func aThemeMustNameOneColorAndStandAlone(text: String) {
        let error = #expect(throws: RenderingError.self) { try JSONDecoder().decode(EffectColor.self, from: Data(text.utf8)) }
        #expect(error?.refusal?.reason == .unknown)
    }

    @Test(arguments: SolvedColorScheme.Role.allCases) func everyRoleReadsByItsName(role: SolvedColorScheme.Role) throws {
        let stored = Data(#"{"theme":"\#(role.rawValue)"}"#.utf8)
        #expect(try JSONDecoder().decode(EffectColor.self, from: stored) == .theme(role))
        #expect(try JSONEncoder().encode(EffectColor.theme(role)) == stored)
    }

    @Test(arguments: [
        (#"{"mixed":["red","blue"],"share":0.25}"#, EffectColor.mixed(.stated(.red), .stated(.blue), share: 0.25)), (#"{"color":"red","opacity":0.5}"#, EffectColor.faded(.stated(.red), to: 0.5))
    ]) func aMixAndAFadeReadWithTheirShares(text: String, expected: EffectColor) throws {
        let color = try JSONDecoder().decode(EffectColor.self, from: Data(text.utf8))
        #expect(color == expected)
    }

    // --- [RESOLUTION]

    @Test(arguments: [(SolvedColorScheme.Role.accent, SolvedColorScheme.Role.raisedSurface), (.raisedSurface, .accent)]) func anOverrideClearsItsOwnRoleAlone(
        role: SolvedColorScheme.Role, other: SolvedColorScheme.Role
    ) throws {
        let expected = Self.palette[role].linearRGBA(.displayP3)
        try #require(expected != .zero)
        let shown = [[:], [other: .zero], [role: .zero]].map { overrides in EffectColor.theme(role).displayP3(in: Self.context(overrides)) }
        #expect(shown == [expected, expected, .zero])
    }

    @Test func anOverrideKeepsLightOutsideItsGamutAndItsOpacity() {
        let light = SIMD4<Float>(1.5, -0.2, 0.3, 0.4)
        let context = Self.context([.accent: light])
        let expected = SIMD4<Float>(1.882_398, -0.271_497, 0.315_753, 0.4)
        #expect(EffectColor.theme(.accent).displayP3(in: context) == light)
        #expect(EffectColor.theme(.accent).sRGB(in: context).snapped(to: expected, within: 1e-4) == expected)
    }

    @Test(arguments: [ColorScheme.light, .dark]) @MainActor func aSurfaceGetsItsColorsInOrderAsItsViewShowsThem(_ scheme: ColorScheme) {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let context = EffectContext(environment: environment, colors: [.stated(.primary), .white, .stated(.primary)])
        expectNoDifference(context.colors[0], context.colors[2])
        #expect((context.colors[0].x < context.colors[1].x) == (scheme == .light))
    }

    @Test func aColorReachesAnHDRVideoSurfaceInItsPrimaries() {
        let red = EffectContext.ResolvedColor(displayP3: SIMD4(1, 0, 0, 1)).straight(in: .extendedLinearBT2020)
        #expect(simd_distance(red, SIMD4(0.753833, 0.045744, -0.001210, 1)) < 0.0005)
    }
}
