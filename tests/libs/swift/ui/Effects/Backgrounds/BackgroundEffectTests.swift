internal import Containers
internal import CustomDump
internal import EffectsLayout
internal import Rendering
internal import ShadingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct BackgroundEffectTests {
    private static let times = stride(from: 0.0, to: 1, by: 1.0 / 120).map { fraction in 10 * 86_400 + fraction }

    private func frame(at time: Double = 0) -> EffectFrame { EffectFrame(size: .square(100), context: EffectContext(time: time)) }

    @Test func aPatternThatRanForDaysMovesAsInItsFirstMinute() throws {
        let ornament = Ornament.truchet
        let steps = try Self.times.map { time in
            let frame = frame(at: time)
            let draw = ornament.draw(in: frame)
            let placed = try draw.placed(as: effect_background_ornament.self, in: frame)
            try #require(placed.payload.count >= MemoryLayout<shading_ornament_rows>.size)
            return placed.head.strap.phase
        }
        expectNoDifference(Set(steps).count, Self.times.count)
        #expect(steps.allSatisfy { phase in (0..<1).contains(phase) })
    }

    @Test func aPlasmaThatRanForDaysStepsEvenly() {
        let plasma = Noise(basis: .magic(depth: 3), changesPerSecond: 1.4)
        let phases = Self.times.map { time in -plasma.layout(cell: .square(1), time: time).place.origin.z }
        #expect(phases.allSatisfy { phase in (0...(2 * .pi)).contains(phase) })
        expectNoDifference(Set(phases).count, Self.times.count)
    }

    @Test func aPatternThatMakesNoBandsIsRefusedEachTimeAndAWholeOneIsNot() {
        let frame = self.frame()
        let empty = Ornament(pattern: unsafe Ornament.Pattern(field_ornament()))
        expectNoDifference([empty, empty, Ornament()].map { ornament in ornament.refusals(in: frame).map(\.place) }, [["pattern"], ["pattern"], []])
    }

    @Test func aPulseEndsWithItsLastRing() throws {
        let pulse = Ornament.hexPulse.with { ornament in ornament.pulses = [.init(origin: SIMD2(0.5, 0.5), time: 2)] }
        let window = try #require(pulse.animationWindows(in: frame())?.first)
        expectNoDifference(window.lowerBound, 2)
        expectNoDifference(pulse.live(in: frame(at: window.upperBound)).count, 0)
        expectNoDifference(pulse.live(in: frame(at: window.upperBound - 0.01)).count, 1)
    }
}
