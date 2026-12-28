internal import CustomDump
internal import Imaging
internal import SwiftUI
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectContextTests {
    @Test(arguments: [ColorScheme.light, .dark]) @MainActor func aSurfaceGetsItsColorsInOrderAsItsViewShowsThem(_ scheme: ColorScheme) {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let context = EffectContext(environment: environment, colors: [.stated(.primary), .white, .stated(.primary)])
        expectNoDifference(context.colors[0], context.colors[2])
        #expect((context.colors[0].x < context.colors[1].x) == (scheme == .light))
    }

    @Test func aColorReachesAnHDRVideoSurfaceInItsPrimaries() {
        let red = EffectContext.convertLinearDisplayP3(SIMD4(1, 0, 0, 1), to: .extendedLinearBT2020)
        #expect(simd_distance(red, SIMD4(0.753833, 0.045744, -0.001210, 1)) < 0.0005)
    }
}
