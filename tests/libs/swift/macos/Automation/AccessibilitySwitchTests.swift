internal import CustomDump
internal import System
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct AccessibilitySwitchTests {
    @Test(arguments: [.success(true), .success(false), .failure(.refused), .failure(.unansweredMayHaveRun)] as [Result<Bool, AutomationError>]) func owesARestoreWhateverTheApplicationAnswers(
        acknowledged: Result<Bool, AutomationError>
    ) {
        var held = AccessibilitySwitch()
        held.wrote(true, acknowledged: acknowledged, launched: true)
        #expect(held.isOwed)
        held.wrote(false, acknowledged: .success(false), launched: true)
        #expect(!held.isOwed)
    }

    @Test(arguments: [(.failure(.unanswered), true), (.failure(.refused), true), (.failure(.system(.noSuchProcess)), false)] as [(Result<Bool, AutomationError>, Bool)])
    func keepsOwingARestoreThatFailedWhileTheApplicationRuns(restored: Result<Bool, AutomationError>, owed: Bool) {
        var held = AccessibilitySwitch()
        held.wrote(true, acknowledged: .success(true), launched: true)
        held.wrote(false, acknowledged: restored, launched: true)
        #expect(held.isOwed == owed)
    }

    @Test func writesAgainAfterSilenceAndOnceAnApplicationThatDeclinedHasLaunched() {
        let answers: [Result<Bool, AutomationError>] = [.success(true), .success(false), .failure(.refused), .failure(.unanswered), .failure(.circuitOpen(retryAfter: .seconds(1)))]
        let settled = [false, true].map { launched in
            answers.map { answer in
                var held = AccessibilitySwitch()
                held.wrote(true, acknowledged: answer, launched: launched)
                return held.isSettled
            }
        }
        expectNoDifference(settled, [[true, false, false, false, false], [true, true, true, false, false]])
    }

    @Test func reportsEachChangeOfServiceOnce() {
        var held = AccessibilitySwitch()
        held.wrote(true, acknowledged: .success(true), launched: true)
        let changes = [true, false, false, true, true].map { served in held.read(served: served) }
        expectNoDifference(changes, [false, true, false, true, false])
    }
}
