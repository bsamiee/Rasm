internal import System
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct ManualAccessibilityTests {
    @Test(arguments: [.success(true), .success(false), .failure(.refused), .failure(.unansweredMayHaveRun)] as [Result<Bool, AutomationError>]) func owesARestoreWhateverTheApplicationAnswers(
        acknowledged: Result<Bool, AutomationError>
    ) {
        var assistance = ManualAccessibility()
        assistance.wrote(true, acknowledged: acknowledged, launched: true)
        #expect(assistance.isOwed)
        assistance.wrote(false, acknowledged: .success(false), launched: true)
        #expect(!assistance.isOwed)
    }

    @Test(arguments: [(.failure(.unanswered), true), (.failure(.refused), true), (.failure(.system(.noSuchProcess)), false)] as [(Result<Bool, AutomationError>, Bool)])
    func keepsOwingARestoreThatFailedWhileTheApplicationRuns(restored: Result<Bool, AutomationError>, owed: Bool) {
        var assistance = ManualAccessibility()
        assistance.wrote(true, acknowledged: .success(true), launched: true)
        assistance.wrote(false, acknowledged: restored, launched: true)
        #expect(assistance.isOwed == owed)
    }

    @Test func writesAgainAfterSilenceAndOnceAnApplicationThatDeclinedHasLaunched() {
        let answers: [Result<Bool, AutomationError>] = [.success(true), .success(false), .failure(.refused), .failure(.unanswered)]
        let settled = [false, true].map { launched in
            answers.map { answer in
                var assistance = ManualAccessibility()
                assistance.wrote(true, acknowledged: answer, launched: launched)
                return assistance.isSettled
            }
        }
        #expect(settled == [[true, false, false, false], [true, true, true, false]])
    }

    @Test func reportsEachChangeOfServiceOnce() {
        var assistance = ManualAccessibility()
        assistance.wrote(true, acknowledged: .success(true), launched: true)
        let changes = [true, false, false, true, true].map { served in assistance.read(served: served) }
        #expect(changes == [false, true, false, true, false])
    }
}
