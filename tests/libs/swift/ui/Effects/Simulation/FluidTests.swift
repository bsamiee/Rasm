internal import CustomDump
internal import Foundation
internal import Rendering
internal import SimulationLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FluidTests {
    private static let keys = ([(0, 0), (1, 2), (2, 2), (3, 1)] as [(Double, Double)]).map { shot, run in simulation_play_key(shot: shot, run: run) }

    @Test func aPlaybackHoldsAndRunsBackByItsKeys() throws {
        let played = try [0.5, 1.5, 2.5].map { shot throws(RenderingError) in try Fluid.Playback(keys: Self.keys).at(shot) }
        expectNoDifference(played.map(\.time), [1, 2, 1.5])
        expectNoDifference(played.map(\.rate), [2, 0, -1])
    }

    @Test func aPlaybackRefusesShotsOutOfOrderAtTheirKey() {
        let error = #expect(throws: RenderingError.self) { try Fluid.Playback(keys: Self.keys.reversed()).at(0.5) }
        expectNoDifference(error?.refusal?.place, "playback.keys[1]")
    }

    @Test func aRecordingNamesTheSlotThatHoldsNoTexture() {
        let error = #expect(throws: RenderingError.self) { try Fluid.Snapshot.textures(in: [nil, NSObject()]) }
        expectNoDifference(error?.refusal?.reason, .malformed)
        expectNoDifference(error?.refusal?.row, 1)
    }

    @Test func aFluidSleepsByTheReadingOfTheStepBeforeItAlone() {
        let steps = (0..<3).map { index in SimulationStep(index: index, time: Double(index) / 60, seconds: index > 0 ? 1.0 / 60 : 0) }
        let activity = FluidActivity()
        activity.expect(steps[0])
        activity.answer(steps[0], with: [1])
        expectNoDifference(activity.awake(before: steps[1]), [1])
        activity.expect(steps[1])
        activity.answer(steps[0], with: [9])
        expectNoDifference(activity.awake(before: steps[2]), [])
        activity.answer(steps[1], with: [2])
        expectNoDifference(activity.awake(before: steps[2]), [2])
        expectNoDifference(activity.awake(before: SimulationStep(index: 2, time: 5, seconds: 1.0 / 60)), [])
    }
}
