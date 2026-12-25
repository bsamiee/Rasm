internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct SubmissionBudgetTests {
    private static let hoursOfSun = 4_380

    @Test(arguments: [0.000_1, 0.000_9, 0.003, 0.04]) func aYearOfHoursIsSentInPiecesTheScreenFitsBetween(_ cost: TimeInterval) async throws {
        var budget = SubmissionBudget(ceiling: 32)
        var pieces: [Range<Int>] = []
        try await budget.spend(on: Self.hoursOfSun) { units throws(RenderingError) in
            pieces.append(units)
            return Double(units.count) * cost
        }
        #expect(pieces.first == 0..<1)
        #expect(pieces.flatMap(\.self) == Array(0..<Self.hoursOfSun))
        #expect(pieces.allSatisfy { units in units.count == 1 || Double(units.count) * cost <= 0.008 })
    }

    @Test func workThatTurnsSlowIsCutAfterOnePiece() async throws {
        var budget = SubmissionBudget(ceiling: 32, target: 0.016)
        var durations: [TimeInterval] = []
        try await budget.spend(on: 2_000) { units throws(RenderingError) in
            let duration = units.map { unit in unit < 1_000 ? 0.000_1 : 0.005 }.reduce(0) { total, cost in total + cost }
            durations.append(duration)
            return duration
        }
        #expect(durations.count { duration in duration > 0.016 } <= 2)
    }

    @Test func cancelledWorkSendsNoFurtherPiece() async {
        let sent = await Task {
            var budget = SubmissionBudget(ceiling: 32)
            var sent = 0
            let outcome = await Result { () async throws(RenderingError) in
                try await budget.spend(on: Self.hoursOfSun) { units throws(RenderingError) in
                    sent += 1
                    unsafe withUnsafeCurrentTask { task in unsafe sent == 3 ? task?.cancel() : nil }
                    return 0.001
                }
            }
            return (sent, outcome.map { _ in true })
        }.value
        #expect(sent.0 == 3)
        #expect(sent.1 == .failure(.cancelled))
    }

    @Test func aPieceThatFailsEndsTheWork() async {
        var budget = SubmissionBudget(ceiling: 32)
        var sent = 0
        let outcome = await Result { () async throws(RenderingError) in
            try await budget.spend(on: Self.hoursOfSun) { units throws(RenderingError) in
                sent += 1
                return try sent < 3 ? 0.001 : { () throws(RenderingError) in throw .metal4Unsupported }()
            }
        }
        #expect(sent == 3)
        #expect(outcome.map { _ in true } == .failure(.metal4Unsupported))
    }

    @Test(arguments: [TimeInterval.nan, .infinity, 0, -1]) func aDurationTheGPUDidNotMeasureKeepsTheSize(_ duration: TimeInterval) {
        var budget = SubmissionBudget(ceiling: 32)
        budget.record(1, in: 0.001)
        budget.record(2, in: duration)
        #expect(budget.units == 2)
    }
}
