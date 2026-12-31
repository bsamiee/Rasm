internal import Foundation
internal import Metal
internal import SchedulingLayout
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct RendererTests {
    @Test func aClockKeepsSignedTicksBeyondFloatingPointPrecision() throws {
        let ticks = Data(#"{"committed":9223372036854775807,"completed":9007199254740993,"next":-9223372036854775808}"#.utf8)
        let clock = try JSONDecoder().decode(scheduling_clock.self, from: ticks)
        #expect([clock.committed, clock.completed, clock.next] == [Int64.max, 9_007_199_254_740_993, .min])
        let encoded = try JSONDecoder().decode([String: Int64].self, from: JSONEncoder().encode(clock))
        #expect(encoded == ["committed": .max, "completed": 9_007_199_254_740_993, "next": .min])
    }

    @Test(arguments: [(Int64.min, Int64.max, 0.25), (Int64.max, Int64.min, 0.0)]) func aMeasurementMustFitTheTimeBetweenCommitAndCompletion(committed: Int64, completed: Int64, expected: Double) {
        var clock = scheduling_clock()
        var measured = 0.25
        let occupied = unsafe scheduling_clock_occupied(&clock, committed, completed, &measured)
        #expect(measured == expected)
        #expect(occupied == expected)
    }

    @Test func aQueueNearTheEndOfTheClockCanStillWait() {
        var clock = scheduling_clock(committed: 0, completed: 0, next: .min)
        let start = Int64.max - 1_000_000_000
        let remaining = unsafe scheduling_clock_remaining(&clock, .shared, start, start)
        #expect(remaining == Double(scheduling_pace.shared.timeout) + 1)
    }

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
        let refusals = unsafe scheduling_commands.refusals(of: stated, at: \.longest)
        #expect(refusals.map(\.place) == refused)
        #expect(refusals.map(\.value) == refused.map { _ in stated })
    }

    @Test(arguments: [(0.1, []), ((0.1 as Float).nextUp, ["scheduling_pace.command"])] as [(Float, [String])]) func aNumberAtTheEndOfItsRangeIsTakenAsTheRecordStoresIt(
        stated: Float, refused: [String]
    ) { #expect(scheduling_pace.refusals(of: stated, at: \.command).map(\.place) == refused) }
}
