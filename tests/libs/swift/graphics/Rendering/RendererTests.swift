internal import Metal
internal import SchedulingLayout
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct RendererTests {
    @Test(arguments: [
        (MTLSize(width: 4_294_967_295, height: 1, depth: 1), 1, true), (MTLSize(width: 4_294_967_296, height: 1, depth: 1), 1, false), (MTLSize(width: 1, height: 4_294_967_296, depth: 1), 1, false),
        (MTLSize(width: 1, height: 1, depth: 4_294_967_296), 1, false), (MTLSize(width: 134_217_728, height: 1, depth: 1), 32, false), (MTLSize(width: 0, height: 1, depth: 1), 1, false),
        (MTLSize(width: -1, height: 1, depth: 1), 1, false)
    ]) func refusesAGridMetalWouldCutShort(_ extent: MTLSize, _ group: Int, _ accepted: Bool) { #expect(extent.isCountable(by: MTLSize(width: group, height: 1, depth: 1)) == accepted) }

    @Test(arguments: [(1_000, 25_001_000, .milliseconds(25)), (20, 10, nil)] as [(UInt64, UInt64, Duration?)]) func ticksLastAsLongAsTheClockOfTheGPUStates(
        _ start: UInt64, _ end: UInt64, _ duration: Duration?
    ) { #expect(TimestampSample(startTicks: start, endTicks: end).duration(timestampFrequency: 1_000_000_000) == duration) }

    @Test(arguments: [(0, 0, []), (0.5, 0.5, []), (1.25, 1, ["scheduling_commands.longest"])] as [(Double, Double, [String])]) func aCommandTakesASecondOfTheGPUAtMost(
        stated: Double, held: Double, refused: [String]
    ) {
        #expect(unsafe scheduling_commands.held(stated, at: \.longest) == held)
        #expect(unsafe scheduling_commands.refusals(of: stated, at: \.longest).map(\.place) == refused)
    }

    @Test(arguments: [(0.1, []), ((0.1 as Float).nextUp, ["scheduling_pace.command"])] as [(Float, [String])]) func aNumberAtTheEndOfItsRangeIsTakenAsTheRecordStoresIt(
        stated: Float, refused: [String]
    ) { #expect(scheduling_pace.refusals(of: stated, at: \.command).map(\.place) == refused) }
}
