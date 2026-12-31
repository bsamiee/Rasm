internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Rendering
internal import ShadingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct BackgroundEffectTests {
    private static func record<Record: BitwiseCopyable>(of effect: some DrawnEffect, at time: Double, as _: Record.Type) -> Record {
        let drawn = effect.draw(in: EffectFrame(size: CGSize(width: 100, height: 100), context: EffectContext(time: time)))
        return unsafe drawn.authored.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) }
    }

    @Test func aPatternThatRanForDaysMovesAsInItsFirstMinute() {
        let (day, frame) = (10.0 * 86_400, 1.0 / 120)
        let steps = (0..<120).map { index in Self.record(of: Ornament.truchet, at: day + Double(index) * frame, as: effect_background_ornament.self).strap.phase }
        expectNoDifference(Set(steps).count, 120)
        #expect(steps.allSatisfy { phase in (0..<1).contains(phase) })
    }

    @Test func aPlasmaThatRanForDaysStepsEvenly() {
        let (day, frame) = (10.0 * 86_400, 1.0 / 120)
        let plasma = Noise(basis: .magic(depth: 3), changesPerSecond: 1.4)
        let phases = (0..<120).map { index in -plasma.layout(cell: CGSize(width: 1, height: 1), time: day + Double(index) * frame).place.origin.z }
        #expect(phases.allSatisfy { phase in (0...(2 * .pi)).contains(phase) })
        expectNoDifference(Set(phases).count, 120)
    }

    @Test func aPatternThatMakesNoBandsIsRefusedEachTimeAndAWholeOneIsNot() {
        let frame = EffectFrame(size: CGSize(width: 100, height: 100))
        let empty = Ornament(pattern: unsafe Ornament.Pattern(field_ornament()))
        expectNoDifference([empty, empty, Ornament()].map { ornament in ornament.refusals(in: frame).map(\.place) }, [["pattern"], ["pattern"], []])
    }

    @Test func aPulseEndsWithItsLastRing() throws {
        let pulse = Ornament.hexPulse.with { ornament in ornament.pulses = [.init(origin: SIMD2(0.5, 0.5), time: 2)] }
        let frame = { (time: Double) in EffectFrame(size: CGSize(width: 100, height: 100), context: EffectContext(time: time)) }
        let window = try #require(pulse.animationWindows(in: frame(0))?.first)
        expectNoDifference(window.lowerBound, 2)
        expectNoDifference(pulse.live(in: frame(window.upperBound)).count, 0)
        expectNoDifference(pulse.live(in: frame(window.upperBound - 0.01)).count, 1)
    }
}
