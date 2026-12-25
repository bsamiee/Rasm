internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Refused: Error {}

private struct RefusingButtons: View {
    let heard: @MainActor (String) -> Void
    let mounted: @MainActor (Namespace.ID) -> Void
    @Namespace private var names

    var body: some View {
        let refuse = { @MainActor () async throws(Refused) in throw Refused() }
        VStack {
            AsyncActionButton("Save", triggerID: ActionTriggerID("save", in: names), action: refuse)
            AsyncActionButton("Export", triggerID: ActionTriggerID("export", in: names), onFailure: { _ in heard("button") }, action: refuse)
            AsyncActionButton("Upload", triggerID: ActionTriggerID("upload", in: names), action: refuse).onActionFailure { _ in heard("group") }
        }.onActionFailure { _ in heard("form") }.onAppear { mounted(names) }
    }
}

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
    @MainActor @Test(arguments: [("save", "form"), ("export", "button"), ("upload", "group")]) func theNearestHandlerAloneHearsAFailedAction(button: String, handler: String) throws {
        let triggers = ActionTriggerCenter()
        var names: Namespace.ID?
        var heard: [String] = []
        let host = Offscreen().host(RefusingButtons(heard: { heard.append($0) }, mounted: { names = $0 }).actionTriggerCenter(triggers), size: CGSize(width: 240, height: 160))
        try withExtendedLifetime(host) {
            let started = try triggers.trigger(button, in: #require(names))
            #expect(started)
            #expect(heard == [handler])
        }
    }
}
