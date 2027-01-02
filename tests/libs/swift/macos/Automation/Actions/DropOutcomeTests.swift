internal import CustomDump
internal import System
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let unseen = ActionStep.StepOutcome(proof: .unanswered, tried: [ActionStep.StepOutcome.Attempt(route: .window, failure: .noChangeSeen)])
private let changed = ActionStep.StepOutcome(proof: .change, evidence: ActionStep.StepOutcome.Evidence(ref: 4, change: .selection))

private func resolved(_ notifications: [DragNotification], confirming confirmed: Result<ActionStep.StepOutcome, AutomationError>) -> Result<ActionStep.StepOutcome, AutomationError> {
    notifications.reduce(DropOutcome.unreported) { outcome, notification in outcome.receiving(notification) }.resolving(confirmed)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DropOutcomeTests {
    @Test(arguments: [[.began, .allowed, .refused, .ended], [.began, .allowed, .disallowed, .ended], [.began, .disallowed]] as [[DragNotification]])
    func aDropTheTargetDoesNotTakeIsRefusedWhateverElseChanged(notifications: [DragNotification]) {
        expectNoDifference([unseen, changed].map { outcome in resolved(notifications, confirming: .success(outcome)) }, [.failure(.dropRefused), .failure(.dropRefused)])
    }

    @Test func aDropTheTargetTookProvesTheStepWhereNoChangeWasSeen() {
        let notifications: [DragNotification] = [.began, .disallowed, .allowed, .accepted, .ended]
        expectNoDifference([unseen, changed].map { outcome in resolved(notifications, confirming: .success(outcome)) }, [.success(ActionStep.StepOutcome(proof: .accepted)), .success(changed)])
    }

    @Test(arguments: [[], [.began, .ended], [.began, .disallowed, .allowed, .ended]] as [[DragNotification]]) func anAppThatNamesNoOutcomeOfTheDropLeavesTheStepAsItWasSeen(
        notifications: [DragNotification]
    ) { expectNoDifference([unseen, changed].map { outcome in resolved(notifications, confirming: .success(outcome)) }, [.success(unseen), .success(changed)]) }

    @Test func anAppThatQuitsDuringTheDropIsReportedAsGone() { expectNoDifference(resolved([.began, .disallowed], confirming: .failure(.system(.noSuchProcess))), .failure(.system(.noSuchProcess))) }
}
