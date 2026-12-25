internal import CustomDump
internal import System
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let unseen = ActionStep.StepOutcome(proof: .unanswered, tried: [ActionStep.StepOutcome.Attempt(route: .window, failure: .noChangeSeen)])
private let changed = ActionStep.StepOutcome(proof: .change, evidence: ActionStep.StepOutcome.Evidence(ref: 4, change: .selection))

private func reported(_ notices: [DragNotice], confirming confirmed: Result<ActionStep.StepOutcome, AutomationError>) -> Result<ActionStep.StepOutcome, AutomationError> {
    notices.reduce(DropAnswer.silent) { (answer: DropAnswer, notice: DragNotice) -> DropAnswer in answer.hearing(notice) }.deciding(confirmed)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DropAnswerTests {
    @Test(arguments: [[.began, .allowed, .refused, .ended], [.began, .allowed, .disallowed, .ended], [.began, .disallowed]] as [[DragNotice]])
    func aDropTheTargetDoesNotTakeIsRefusedWhateverElseChanged(notices: [DragNotice]) {
        expectNoDifference([unseen, changed].map { outcome in reported(notices, confirming: .success(outcome)) }, [.failure(.dropRefused), .failure(.dropRefused)])
    }

    @Test func aDropTheTargetTookProvesTheStepWhereNoChangeWasSeen() {
        let notices: [DragNotice] = [.began, .disallowed, .allowed, .accepted, .ended]
        expectNoDifference([unseen, changed].map { outcome in reported(notices, confirming: .success(outcome)) }, [.success(ActionStep.StepOutcome(proof: .accepted)), .success(changed)])
    }

    @Test(arguments: [[], [.began, .ended], [.began, .disallowed, .allowed, .ended]] as [[DragNotice]]) func anAppThatNamesNoOutcomeOfTheDropLeavesTheStepAsItWasSeen(notices: [DragNotice]) {
        expectNoDifference([unseen, changed].map { outcome in reported(notices, confirming: .success(outcome)) }, [.success(unseen), .success(changed)])
    }

    @Test func anAppThatQuitsDuringTheDropIsReportedAsGone() { expectNoDifference(reported([.began, .disallowed], confirming: .failure(.system(.noSuchProcess))), .failure(.system(.noSuchProcess))) }
}
