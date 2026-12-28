internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct SubmissionBudgetTests {
    private static let hoursOfSun = 4_380

    private static func pieces(of count: Int, within budget: SubmissionBudget, costing cost: (Int) -> TimeInterval) async throws -> [(units: Range<Int>, seconds: TimeInterval)] {
        var budget = budget
        var pieces: [(units: Range<Int>, seconds: TimeInterval)] = []
        try await budget.spend(on: count) { units throws(RenderingError) in
            let seconds = units.reduce(0) { total, unit in total + cost(unit) }
            pieces.append((units, seconds))
            return seconds
        }
        return pieces
    }

    @Test(arguments: [0.000_1, 0.000_9, 0.003, 0.04]) func aYearOfHoursIsSentInPiecesTheScreenFitsBetween(_ cost: TimeInterval) async throws {
        let pieces = try await Self.pieces(of: Self.hoursOfSun, within: SubmissionBudget(ceiling: 32)) { _ in cost }
        #expect(pieces.first?.units == 0..<1)
        expectNoDifference(pieces.flatMap(\.units), Array(0..<Self.hoursOfSun))
        #expect(pieces.allSatisfy { piece in piece.units.count == 1 || piece.seconds <= 0.008 })
    }

    @Test func workThatTurnsSlowIsCutAfterOnePieceAndGrowsAgain() async throws {
        let slow = 1_000..<1_100
        let pieces = try await Self.pieces(of: 2_000, within: SubmissionBudget(ceiling: 32, target: 0.016)) { unit in slow.contains(unit) ? 0.005 : 0.000_1 }
        expectNoDifference(pieces.flatMap(\.units), Array(0..<2_000))
        #expect(pieces.count { piece in piece.seconds > 0.016 } <= 2)
        #expect(pieces.contains { piece in piece.units.count == 32 && piece.units.upperBound <= slow.lowerBound })
        #expect(pieces.contains { piece in piece.units.count == 32 && piece.units.lowerBound >= slow.upperBound })
    }

    @Test func cancelledWorkSendsNoFurtherPiece() async {
        let work = Task {
            var budget = SubmissionBudget(ceiling: 32)
            var sent = 0
            let outcome = await Result { () async throws(RenderingError) in
                try await budget.spend(on: Self.hoursOfSun) { _ throws(RenderingError) in
                    sent += 1
                    unsafe withUnsafeCurrentTask { task in unsafe sent == 3 ? task?.cancel() : nil }
                    return 0.001
                }
            }
            return (sent, outcome.map { _ in true })
        }
        let (sent, outcome) = await work.value
        #expect(sent == 3)
        #expect(outcome == .failure(.cancelled))
    }

    @Test(arguments: [TimeInterval.nan, .infinity, 0, -1]) func aDurationTheGPUDidNotMeasureKeepsTheSize(_ duration: TimeInterval) {
        var budget = SubmissionBudget(ceiling: 32)
        budget.record(1, in: 0.001)
        budget.record(2, in: duration)
        #expect(budget.units == 2)
    }
}
