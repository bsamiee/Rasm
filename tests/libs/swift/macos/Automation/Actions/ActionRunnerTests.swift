internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let failed = AutomationError.noChangeSeen

private let batches: [(batch: ActionPolicy.Batch, second: ApplicationSession.BatchEntry, outcomes: [Result<ActionStep.StepOutcome.Proof, AutomationError>])] = [
    (.sequential, .init(outcome: .success(.init(proof: .delivered))), [.success(.delivered), .success(.delivered), .success(.delivered)]),
    (.sequential, .init(outcome: .failure(failed)), [.success(.delivered), .failure(failed), .success(.skipped)]),
    (.sequential, .init(outcome: .success(.init(proof: .unanswered))), [.success(.delivered), .success(.unanswered), .success(.skipped)]),
    (.independent, .init(outcome: .failure(failed)), [.success(.delivered), .failure(failed), .success(.delivered)]),
    (.independent, .init(outcome: .success(.init(proof: .exit))), [.success(.delivered), .success(.exit), .success(.skipped)]),
    (.independent, .init(outcome: .failure(.system(.noSuchProcess))), [.success(.delivered), .failure(.system(.noSuchProcess)), .success(.skipped)]),
    (.independent, .init(outcome: .failure(.cancelled), interrupted: true), [.success(.delivered), .failure(.cancelled), .success(.skipped)])
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ActionRunnerTests {
    private func performed(
        _ count: Int, batch: ActionPolicy.Batch = .sequential, standing: [CGWindowID] = [], attempting attempt: (Int) async -> ApplicationSession.BatchEntry
    ) async throws -> (outcomes: [Result<ActionStep.StepOutcome, AutomationError>], stepped: [Int], drains: Int) {
        let steps = try (0..<count).map { ref in try JSONDecoder().decode(ActionStep.self, from: Data(#"{"_tag":"press","at":\#(ref)}"#.utf8)) }
        let (stepped, drained) = (Recorded<Int>(), Recorded<Void>())
        let result = await ApplicationSession.BatchEntry.perform(
            steps, batch: batch, stepping: stepped.append, attempting: { index, _ in await attempt(index) }, closed: { false },
            draining: {
                drained.append(())
                return []
            }, listing: { standing })
        return (result.outcomes, stepped.elements, drained.elements.count)
    }

    @Test(arguments: batches) func aBatchStopsOnlyWhereItsNextStepCannotStand(
        batch: ActionPolicy.Batch, second: ApplicationSession.BatchEntry, outcomes: [Result<ActionStep.StepOutcome.Proof, AutomationError>]
    ) async throws {
        let result = try await performed(3, batch: batch) { index in index == 1 ? second : .init(outcome: .success(.init(proof: .delivered))) }
        expectNoDifference(result.outcomes.map { outcome in outcome.map(\.proof) }, outcomes)
        expectNoDifference(result.stepped, outcomes.last == .success(.skipped) ? [0, 1] : [0, 1, 2])
        expectNoDifference(result.drains, 1)
    }

    @Test func aBatchCancelledBetweenStepsFailsTheNextAndBlocksTheRestOnIt() async throws {
        let result = try await Task {
            try await performed(3, batch: .independent) { _ in
                Task.cancelCurrent()
                return .init(outcome: .success(.init(proof: .delivered)))
            }
        }.value
        expectNoDifference(result.outcomes, [.success(.init(proof: .delivered)), .failure(.cancelled), .success(.init(proof: .skipped, blockedBy: 1))])
        expectNoDifference(result.stepped, [0])
    }

    @Test func aStepNamesTheMenusItLeftOpen() async throws {
        let result = try await performed(1, standing: [8]) { _ in .init(outcome: .success(.init(proof: .delivered)), opened: [7, 8]) }
        expectNoDifference(result.outcomes, [.success(.init(proof: .delivered, popUps: [.init(window: 7, closed: true), .init(window: 8, closed: false)]))])
    }

    // --- [INTERRUPTIONS]

    @Test(arguments: [(true, .success(.exit)), (false, .success(.delivered))] as [(Bool, Result<ActionStep.StepOutcome.Proof, AutomationError>)]) func anExitDuringAStepOutranksItsAnswer(
        exits: Bool, outcome: Result<ActionStep.StepOutcome.Proof, AutomationError>
    ) async {
        let (ended, end) = AsyncStream<Void>.makeStream()
        let entry = await ApplicationSession.BatchEntry.run(
            exits: ended, stops: AsyncStream<Void>.makeStream().stream, hasExited: { exits },
            executing: {
                (exits ? end : nil)?.yield()
                _ = exits ? await Result(catching: Task.waitForCancellation) : nil
                return .init(outcome: .success(.init(proof: .delivered)))
            })
        expectNoDifference(entry.outcome.map(\.proof), outcome)
        expectNoDifference(entry.interrupted, exits)
    }
}
