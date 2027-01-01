internal import CustomDump
internal import Encoding
internal import Foundation
internal import Rendering
internal import SimulationLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FluidTests {
    private static let keys = ([(0, 0), (1, 2), (2, 2), (3, 1)] as [(Double, Double)]).map { shot, run in simulation_play_key(shot: shot, run: run) }

    @Test func aCopiedSceneAndItsCatalogEntryKeepTheSameInjector() throws {
        let ink = unsafe simulation_fluid_scene.injectedInk
        let copy = unsafe ink
        let presets = unsafe simulation_fluid_scene.presets
        let index = unsafe presets.firstIndex { preset in unsafe preset.name == "injectedInk" }
        let listed = unsafe presets[try #require(index)]
        let rows = unsafe ink.sources
        let entry = unsafe listed.value.sources
        let duplicate = unsafe copy.sources
        let shared = unsafe [rows.first == entry.first, rows.first == duplicate.first]
        #expect(shared == [true, true])
        let counts = unsafe [rows.count, entry.count, duplicate.count, simulation_fluid_scene.stillAir.sources.count]
        #expect(counts == [1, 1, 1, 0])
        let offsets = unsafe [rows.offset, entry.offset, duplicate.offset]
        #expect(offsets == [0, 0, 0])
        let held = unsafe rows.first?.pointee
        let source = try #require(held)
        #expect(source.shape.radius == 0.004)
        #expect(source.active.x == 0)
        #expect(source.active.y == 0.25)
    }

    @Test func editsKeepFluidAndFuelUnderTheirOwnNames() throws {
        let base = AuthoredRecord(simulation_fluid_numbers(fluid: .air, fuel: .gas))
        let dragged = base.setting(\simulation_fluid_numbers.fluid.drag, to: 2)
        let burning = dragged.setting(\simulation_fluid_numbers.fuel.rate, to: 3)
        let stated = try burning.stated(by: .effects([:]))
        #expect(stated["fluid"]?["drag"] == .integer(2))
        #expect(stated["fuel"]?["rate"] == .integer(3))
        let separate = dragged.stated(as: simulation_fluid_numbers.self)
        #expect(separate.fluid.drag == 2)
        #expect(separate.fuel == .gas)
    }

    @Test func aPlaybackHoldsAndRunsBackByItsKeys() throws {
        let playback = Fluid.Playback(keys: Self.keys)
        let played = try [0.5, 1.5, 2.5].map(playback.at)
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

    @Test func aFluidSleepsByTheReadingOfTheStepBeforeItAlone() throws {
        let steps = (0..<3).map { index in SimulationStep(index: index, time: Double(index) / 60, seconds: index > 0 ? 1.0 / 60 : 0) }
        let activity = FluidActivity()
        activity.expect(steps[0])
        activity.answer(steps[0], with: [1])
        expectNoDifference(try activity.awake(before: steps[1]), [1])
        activity.expect(steps[1])
        activity.answer(steps[0], with: [9])
        expectNoDifference(try activity.awake(before: steps[2]), [])
        activity.answer(steps[1], with: [2])
        expectNoDifference(try activity.awake(before: steps[2]), [2])
        expectNoDifference(try activity.awake(before: SimulationStep(index: 2, time: 5, seconds: 1.0 / 60)), [])
    }
}
