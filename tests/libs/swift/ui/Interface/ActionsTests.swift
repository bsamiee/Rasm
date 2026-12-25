internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct ActionsTests {
    @MainActor @Test func aCancelledActionKeepsItsPlaceUntilItHasEnded() async {
        let (answers, answer) = AsyncStream<Void>.makeStream()
        let (ends, end) = AsyncStream<Void>.makeStream()
        let upload = Task { await answers.first { @Sendable _ in true } }
        let runner = AsyncActionRunner<Never>()
        var toldToStop: [Bool] = []
        let start = { @MainActor in
            runner.start(
                isEnabled: true,
                action: { _ in
                    _ = await upload.value
                    toldToStop.append(Task.isCancelled)
                }, onCompletion: { _ in end.yield() })
        }
        let first = start()
        runner.cancel()
        let overlapping = start()
        #expect((first, overlapping) == (true, false))
        answer.yield()
        _ = await ends.first { @Sendable _ in true }
        #expect(toldToStop == [true])
        let next = start()
        #expect(next)
    }

    @MainActor @Test func anActionThatNeverWaitsIsDoneWithItsClick() {
        let runner = AsyncActionRunner<Never>()
        var runs = 0
        runner.start(isEnabled: true, action: { _ in runs += 1 }, onCompletion: { _ in })
        #expect(runs == 1)
        #expect(runner.canStart(isEnabled: true))
    }
}
