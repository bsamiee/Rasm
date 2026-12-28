internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct BackgroundEffectTests {
    private static func record<Record: BitwiseCopyable>(of effect: some DrawnEffect, at time: Double, as _: Record.Type) -> Record {
        let drawn = effect.draw(in: EffectFrame(size: CGSize(width: 100, height: 100), context: EffectContext(time: time)))
        return unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) }
    }

    @Test func aPatternThatRanForDaysMovesAsInItsFirstMinute() {
        let (day, frame) = (10.0 * 86_400, 1.0 / 120)
        let steps = (0..<120).map { index in Self.record(of: Truchet(speed: 0.16), at: day + Double(index) * frame, as: EffectsLayout.shader_truchet.self).phase }
        expectNoDifference(Set(steps).count, 120)
        #expect(steps.allSatisfy { phase in (0..<1).contains(phase) })
    }

    @Test func aPlasmaThatRanForDaysStepsEvenly() {
        let (day, frame) = (10.0 * 86_400, 1.0 / 120)
        let plasma = WarpEffect.Noise(basis: .magic(depth: 3), evolution: 1.4)
        let phases = (0..<120).map { index in plasma.layout(cell: CGSize(width: 1, height: 1), rise: 0, evolution: 0, time: day + Double(index) * frame).evolution }
        #expect(phases.allSatisfy { phase in (0...(2 * .pi)).contains(phase) })
        expectNoDifference(Set(phases).count, 120)
    }

    @Test func lightningFlashesOnceASecondUnlessItsCallerSaysMore() {
        expectNoDifference(Lightning().flashesPerSecond, 1)
        expectNoDifference(Lightning().withoutFlashes.drivers, [])
        expectNoDifference(ImageEffectChain([Lightning()]).withoutFlashes.drivers, [])
    }

    @Test func aPulseEndsWithItsLastRing() throws {
        let pulse = HexPulse(events: [.init(origin: SIMD2(0.5, 0.5), time: 2)])
        let window = try #require(pulse.animationWindows(in: EffectFrame(size: CGSize(width: 100, height: 100)))?.first)
        expectNoDifference(window.lowerBound, 2)
        expectNoDifference(Self.record(of: pulse, at: window.upperBound, as: EffectsLayout.shader_hex_pulse.self).waves, 0)
        expectNoDifference(Self.record(of: pulse, at: window.upperBound - 0.01, as: EffectsLayout.shader_hex_pulse.self).waves, 1)
    }
}
