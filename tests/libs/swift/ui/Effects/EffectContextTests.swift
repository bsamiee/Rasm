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

    @Test(arguments: [(10.01, 30_000.0 / 1001), (2.5, 24.0), (0.5, 59.94)]) func aTimeOneLoopLaterCountsAndTurnsAlike(_ loop: Double, _ rate: Double) {
        let pictures = (0..<Int((loop * rate).rounded())).map { picture in Double(picture) / rate }
        func read(_ pass: Double) -> [SIMD3<Double>] {
            pictures.map { time in
                let context = EffectContext(time: time + pass * loop).with { shown in shown.loop = loop }
                return SIMD3(Double(context.period(rate)), context.looped(context.time), sin(2 * .pi * context.cycle(0.37)))
            }
        }
        let first = read(0)
        #expect([1.0, 2.0].flatMap { pass in zip(first, read(pass)).filter { one, later in simd_distance(one, later) > 1e-6 } }.isEmpty)
    }
}
