internal import Foundation
internal import Rendering
internal import SimulationLayout
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SimulationClockTests {
    @Test(arguments: [9_007_199_254_740_993, .max] as [UInt64]) func historySurvivesCodingWithoutRounding(bytes: UInt64) throws {
        let clock = simulation_clock(frame: 0.025, history: bytes)
        let stored = try JSONEncoder().encode(clock)
        let decoder = JSONDecoder()
        #expect(try decoder.decode([String: Decimal].self, from: stored)["history"] == Decimal(bytes))
        let read = try decoder.decode(simulation_clock.self, from: stored)
        #expect(read.frame == 0.025)
        #expect(read.history == bytes)
    }

    @MainActor @Test func aControlNeedsAListedFieldWithAnExactlyRepresentableRange() throws {
        struct Timeline: ListedRecord, BitwiseCopyable {
            var frame: UInt64 = 0
            var history: UInt64 = 0

            static let storage = unsafe RecordStorage<Timeline>(generated: #"""
                {"root":"Timeline","records":{"Timeline":{"size":16,"stride":16,"alignment":8,"fields":[
                {"name":"frame","type":"uint64_t","scalar":"uint64","offset":0,"size":8,"alignment":8},
                {"name":"history","type":"uint64_t","scalar":"uint64","offset":8,"size":8,"alignment":8}]}},"parameters":[
                {"path":"frame","title":"Frame","kind":"number","scalar":"uint64","least":0,"most":9007199254740992},
                {"path":"history","title":"History","kind":"number","scalar":"uint64","least":0,"most":9007199254740993}]}
                """#)
        }
        let clock = Binding.constant(simulation_clock())
        #expect(ParameterControl(\.frame, of: clock) != nil)
        #expect(ParameterControl(\.history, of: clock) == nil)
        #expect(ParameterControl(\.seed, of: .constant(simulation_mouth())) != nil)
        let timeline = Binding.constant(Timeline())
        try #require(Timeline.parameter(\.history) != nil)
        #expect(ParameterControl(\.frame, of: timeline) != nil)
        #expect(ParameterControl(\.history, of: timeline) == nil)
    }

    @Test(arguments: [(0.05, 0.05), (0.1, 0.1), (0.6, 0.1)]) func aHitchMovesASimulationByItsLongestLagAlone(gap: Double, lag: Double) throws {
        let clock = SimulationClock(mostLag: 0.1)
        var shown = SolverCourse(by: clock, from: SolverCourse.State(step: SimulationStep(index: 60, time: 1, seconds: 1.0 / 60), start: 0))
        let found = try shown.way(to: 1 + gap)
        let way = try #require(found)
        let next = try #require(shown.steps(along: way, until: 1 + gap).first)
        #expect(abs(1 + gap - (next.time - next.seconds) - lag) < 1e-9)
    }

    @Test(arguments: [(nil, 0.0), (1, 8), (3, 6)] as [(Int?, Double)]) func aFailedHistoryReadLeavesTheNextRewindIntact(pictures: Int?, first: Double) throws {
        let clock = SimulationClock(stepsPerSecond: 8, mostSteps: 2)
        var course = SolverCourse(by: clock)
        let opening = course.mark
        #expect(throws: RenderingError.unmet(.region)) {
            try course.way(to: 1) { step throws(RenderingError) in
                switch step.index {
                case 6: throw .unmet(.region)
                case ..<6: throw .cancelled
                default: Pass.Plan.Past(pictures: nil)
                }
            }
        }
        #expect(course.mark == opening)
        let retry = try course.way(to: 1) { _ in Pass.Plan.Past(pictures: pictures) }
        #expect(retry?.next == first)
        #expect(retry?.begins == true)
    }
}
