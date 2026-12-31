internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Refused: Error {}

private struct RefusingButtons: View {
    let runs: [String: ActionRun]
    let heard: @MainActor (String) -> Void

    var body: some View {
        let refuse = { @MainActor () async throws(Refused) in throw Refused() }
        VStack {
            AsyncActionButton("Save", run: runs["form"], action: refuse)
            AsyncActionButton("Export", run: runs["button"], onFailure: { _ in heard("button") }, action: refuse)
            AsyncActionButton("Upload", run: runs["group"], action: refuse).onActionFailure { _ in heard("group") }
        }.onActionFailure { _ in heard("form") }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct ActionsTests {
    @Test(.timeLimit(.minutes(1)), arguments: [(ActionConcurrencyPolicy.ignoreWhileRunning, false), (.cancelWhileRunning, false), (.restartLatest, true)])
    func aReplacementOwnsTheResultEvenWhileTheCancelledActionFinishes(policy: ActionConcurrencyPolicy, replaces: Bool) async {
        let (answers, answer) = AsyncStream<Void>.makeStream()
        let (ends, end) = AsyncStream<Void>.makeStream()
        let upload = Task { await answers.first { @Sendable _ in true } }
        let run = ActionRun()
        var results: [String] = []
        var cancelled = false
        run.start(
            action: { _ in
                _ = await upload.value
                cancelled = Task.isCancelled
                (replaces ? end : nil)?.yield()
            },
            onCompletion: { (result: Result<Void, Never>?) in
                results.append(result == nil ? "cancelled" : "old")
                end.yield()
            })
        let cancel = policy == .ignoreWhileRunning ? run.cancel() : false
        #expect(cancel == (policy == .ignoreWhileRunning))
        let start = { @MainActor in run.start(policy, action: { _ in }, onCompletion: { (_: Result<Void, Never>?) in results.append("new") }) }
        let overlapping = start()
        #expect(overlapping == replaces)
        #expect(run.isRunning != replaces)
        #expect(results == (replaces ? ["new"] : []))
        answer.yield()
        _ = await ends.first { @Sendable _ in true }
        #expect(cancelled)
        #expect(!run.isRunning)
        #expect(results == (replaces ? ["new"] : ["cancelled"]))
        let next = start()
        #expect(next)
        #expect(results == (replaces ? ["new", "new"] : ["cancelled", "new"]))
    }

    @Test func anActionThatNeverWaitsIsDoneWithItsClick() {
        let run = ActionRun()
        var runs = 0
        run.start(action: { _ in runs += 1 }, onCompletion: { (_: Result<Void, Never>?) in })
        #expect(runs == 1)
        #expect(!run.isRunning)
    }

    @Test func aButtonThatLeavesKeepsTheActionOfTheOneThatReplacedIt() {
        let run = ActionRun()
        let (leaving, arriving) = (ActionRun(), ActionRun())
        var pressed: [String] = []
        let press = { (name: String) in
            { @MainActor in
                pressed.append(name)
                return true
            }
        }
        run.attach(ObjectIdentifier(leaving), action: press("leaving"))
        run.attach(ObjectIdentifier(arriving), action: press("arriving"))
        run.detach(ObjectIdentifier(leaving))
        let started = run.start()
        run.detach(ObjectIdentifier(arriving))
        let abandoned = run.start()
        #expect((started, abandoned) == (true, false))
        #expect(pressed == ["arriving"])
    }

    @Test(arguments: [(150, 100, 1), (-1, 4, 0), (1, 4, 0.25), (0, 0, nil), (3, nil, nil)] as [(Int, Int?, Double?)]) func aFractionOutsideItsRangeIsNeverDrawn(
        completed: Int, total: Int?, drawn: Double?
    ) {
        let progress = ProgressManager(totalCount: nil)
        progress.setCounts { done, whole in (done, whole) = (completed, total) }
        #expect(progress.determinateFraction == drawn)
    }

    @Test(arguments: [(0.85, 100, 0.85, 6800), (0.65, 4, 0.75, 6000), (2, 5, 1, 8000)]) func aPaceStopsAtTheNearestWholeStep(through: Double, steps: Int, completed: Double, milliseconds: Int) async {
        let progress = ProgressManager(totalCount: nil)
        let clock = HeldClock()
        let started = clock.now
        await progress.advance(over: .seconds(8), through: through, steps: steps, clock: clock)
        #expect(progress.determinateFraction == completed)
        #expect(started.duration(to: clock.now) == .milliseconds(milliseconds))
    }

    @Test(arguments: ["form", "button", "group"]) func theNearestHandlerAloneHearsAFailedAction(handler: String) {
        let run = ActionRun()
        var heard: [String] = []
        let host = Offscreen().host(RefusingButtons(runs: [handler: run]) { heard.append($0) }, size: CGSize(width: 240, height: 160))
        withExtendedLifetime(host) {
            let started = run.start()
            #expect(started)
            #expect(heard == [handler])
        }
    }
}
