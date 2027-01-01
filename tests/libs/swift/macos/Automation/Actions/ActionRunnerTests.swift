internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let delivered = ApplicationSession.BatchEntry(outcome: .success(.init(proof: .delivered)))
private let refused = ApplicationSession.BatchEntry(outcome: .failure(.noChangeSeen))

private let batches: [(batch: ActionPolicy.Batch, second: ApplicationSession.BatchEntry, continues: Bool)] = [
    (.sequential, delivered, true), (.sequential, refused, false), (.sequential, .init(outcome: .success(.init(proof: .unanswered))), false), (.independent, refused, true),
    (.independent, .init(outcome: .success(.init(proof: .exit))), false), (.independent, .init(outcome: .failure(.system(.noSuchProcess))), false),
    (.independent, .init(outcome: .failure(.cancelled), interrupted: true), false)
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ActionRunnerTests {
    private func performed(
        _ count: Int, batch: ActionPolicy.Batch = .sequential, standing: [CGWindowID] = [], attempting attempt: (Int) async -> ApplicationSession.BatchEntry
    ) async throws -> (outcomes: [Result<ActionStep.StepOutcome, AutomationError>], stepped: [Int]) {
        let steps = try (0..<count).map { ref in try ActionStep.press(.control(ref)) }
        let stepped = Recorded<Int>()
        let result = await confirmation { drained in
            await ApplicationSession.BatchEntry.perform(
                steps, batch: batch, stepping: stepped.append, attempting: { index, _ in await attempt(index) }, closed: { false },
                draining: {
                    drained()
                    return []
                }, listing: { standing })
        }
        return (result.outcomes, stepped.elements)
    }

    @Test(arguments: batches) func aBatchStopsOnlyWhereItsNextStepCannotStand(batch: ActionPolicy.Batch, second: ApplicationSession.BatchEntry, continues: Bool) async throws {
        let submitted = [delivered, second, delivered]
        let result = try await performed(submitted.count, batch: batch) { submitted[$0] }
        expectNoDifference(result.outcomes, [delivered.outcome, second.outcome, continues ? delivered.outcome : .success(.init(proof: .skipped, blockedBy: 1))])
        expectNoDifference(result.stepped, continues ? [0, 1, 2] : [0, 1])
    }

    @Test func aBatchCancelledBetweenStepsFailsTheNextAndBlocksTheRestOnIt() async throws {
        let result = try await Task {
            try await performed(3, batch: .independent) { _ in
                Task.cancelCurrent()
                return delivered
            }
        }.value
        expectNoDifference(result.outcomes, [delivered.outcome, .failure(.cancelled), .success(.init(proof: .skipped, blockedBy: 1))])
        expectNoDifference(result.stepped, [0])
    }

    @Test func aStepNamesTheMenusItLeftOpen() async throws {
        let result = try await performed(1, standing: [8]) { _ in .init(outcome: delivered.outcome, opened: [7, 8]) }
        expectNoDifference(result.outcomes, [.success(.init(proof: .delivered, popUps: [.init(window: 7, closed: true), .init(window: 8, closed: false)]))])
    }

    @Test(arguments: [true, false]) func anExitDuringAStepOutranksItsAnswer(exits: Bool) async {
        let (ended, end) = AsyncStream<Void>.makeStream()
        let interrupted = { @Sendable in
            end.yield()
            _ = await Result(catching: Task.waitForCancellation)
            return delivered
        }
        let entry = await ApplicationSession.BatchEntry.run(exits: ended, stops: AsyncStream<Void>.makeStream().stream, hasExited: { exits }, executing: { exits ? await interrupted() : delivered })
        expectNoDifference(entry.outcome, exits ? .success(.init(proof: .exit, observationFailure: .system(.noSuchProcess))) : delivered.outcome)
        expectNoDifference(entry.interrupted, exits)
    }
}
