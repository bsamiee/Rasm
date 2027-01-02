internal import Concurrency
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct ActionsTests {
    private enum Handler: CaseIterable, Codable, Sendable { case form, button, group }

    private let run = ActionRun()

    @Test(.timeLimit(.minutes(1)), arguments: [(ActionConcurrencyPolicy.ignoreWhileRunning, false), (.cancelWhileRunning, false), (.restartLatest, true)])
    func aReplacementOwnsTheResultEvenWhileTheCancelledActionFinishes(policy: ActionConcurrencyPolicy, replaces: Bool) async throws {
        let upload = Deferred<Void, Never>()
        let finished = Deferred<Void, Never>()
        var results: [String?] = []
        let record = { @MainActor (result: String?) in results.append(result) }
        var cancelled = false
        run.start(
            action: { _ in
                _ = await upload.wait()
                cancelled = Task.isCancelled
                finished.resolve()
                return "old"
            }, onSuccess: record, onCancel: { record(nil) })
        let cancel = policy == .ignoreWhileRunning ? run.cancel() : false
        #expect(cancel == (policy == .ignoreWhileRunning))
        let start = { @MainActor in run.start(policy, action: { _ in "new" }, onSuccess: record, onCancel: { record(nil) }) }
        let overlapping = start()
        #expect(overlapping == replaces)
        #expect(run.isRunning != replaces)
        #expect(results == (replaces ? ["new"] : []))
        upload.resolve()
        try await finished.value()
        await run.settled()
        #expect(cancelled)
        #expect(!run.isRunning)
        let expected: [String?] = [replaces ? "new" : nil]
        #expect(results == expected)
        let next = start()
        #expect(next)
        #expect(results == expected + ["new"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func waitingForARunEndsOnceItsAnswerWasHeard(isCancelled: Bool) async {
        let upload = Deferred<Void, Never>()
        var answers = 0
        run.start(action: { _ in _ = await upload.wait() }, onSuccess: { answers += 1 }, onCancel: { answers += 1 })
        #expect(isCancelled == (isCancelled && run.cancel()))
        #expect(run.isRunning)
        upload.resolve()
        await run.settled()
        #expect(answers == 1)
        #expect(!run.isRunning)
    }

    @Test func anActionThatNeverWaitsIsDoneWithItsClick() {
        var runs = 0
        run.start { _ in runs += 1 }
        #expect(runs == 1)
        #expect(!run.isRunning)
    }

    @Test func aButtonThatLeavesKeepsTheActionOfTheOneThatReplacedIt() {
        let (leaving, arriving) = (ActionRun(), ActionRun())
        var pressed: [ObjectIdentifier] = []
        [ObjectIdentifier(leaving), ObjectIdentifier(arriving)].forEach { owner in
            run.attach(owner) {
                pressed.append(owner)
                return true
            }
        }
        run.detach(ObjectIdentifier(leaving))
        let started = run.start()
        run.detach(ObjectIdentifier(arriving))
        let abandoned = run.start()
        #expect((started, abandoned) == (true, false))
        #expect(pressed == [ObjectIdentifier(arriving)])
    }

    @Test(arguments: [(150, 100, 1), (-1, 4, 0), (1, 4, 0.25), (0, 0, nil), (3, nil, nil)] as [(Int, Int?, Double?)]) static func aFractionOutsideItsRangeIsNeverDrawn(
        completed: Int, total: Int?, drawn: Double?
    ) {
        let progress = ProgressManager(totalCount: nil)
        progress.setCounts { done, whole in (done, whole) = (completed, total) }
        #expect(progress.determinateFraction == drawn)
    }

    @Test(arguments: [(0.85, 100, 0.85, 6800), (0.65, 4, 0.75, 6000), (2, 5, 1, 8000)]) static func aPaceStopsAtTheNearestWholeStep(
        through: Double, steps: Int, completed: Double, milliseconds: Int
    ) async {
        let progress = ProgressManager(totalCount: nil)
        let clock = HeldClock()
        let started = clock.now
        await progress.advance(over: .seconds(8), through: through, steps: steps, clock: clock)
        #expect(progress.determinateFraction == completed)
        #expect(started.duration(to: clock.now) == .milliseconds(milliseconds))
    }

    @Test(arguments: Handler.allCases) private func theNearestHandlerAloneHearsAFailedAction(handler: Handler) {
        let runs = [handler: run]
        var heard: [Handler] = []
        let refuse = { @MainActor () async throws(Refusal) in throw Refusal() }
        let buttons = VStack {
            AsyncActionButton("Save", run: runs[.form], action: refuse)
            AsyncActionButton("Export", run: runs[.button], onFailure: { _ in heard.append(.button) }, action: refuse)
            AsyncActionButton("Upload", run: runs[.group], action: refuse).onActionFailure { _ in heard.append(.group) }
        }.onActionFailure { _ in heard.append(.form) }
        let host = Offscreen().host(buttons, size: CGSize(width: 240, height: 160))
        withExtendedLifetime(host) {
            let started = run.start()
            #expect(started)
            #expect(heard == [handler])
        }
    }
}
