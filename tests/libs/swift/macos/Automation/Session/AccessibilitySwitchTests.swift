internal import AccessibilityControl
internal import ApplicationServices.HIServices
internal import CustomDump
internal import System
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct AccessibilitySwitchTests {
    @Test func onlyAnUnansweredActionMayHaveRun() {
        let read = AutomationError(AccessibilityError(.cannotComplete))
        let write = AutomationError(AccessibilityError(.cannotComplete, call: .action))
        expectNoDifference([read, write], [.unanswered, .unansweredMayHaveRun])
    }

    @Test(
        arguments: [
            (.success(true), [true, true], true), (.success(false), [false, true], false), (.failure(.refused), [false, true], false), (.failure(.unanswered), [false, false], false),
            (.failure(.unansweredMayHaveRun), [false, false], true), (.failure(.circuitOpen(retryAfter: .seconds(1))), [false, false], false)
        ] as [(Result<Bool, AutomationError>, [Bool], Bool)]) func enablingDistinguishesRetryFromRestoration(
            acknowledged: Result<Bool, AutomationError>, settledBeforeAndAfterLaunch: [Bool], owed: Bool
        )
    {
        let states = [false, true].map { launched in
            var held = AccessibilitySwitch()
            held.wrote(true, acknowledged: acknowledged, launched: launched)
            return held
        }
        expectNoDifference(states.map(\.isSettled), settledBeforeAndAfterLaunch)
        expectNoDifference(states.map(\.isOwed), [owed, owed])
    }

    @Test(
        arguments: [(.success(false), false), (.failure(.unanswered), true), (.failure(.unansweredMayHaveRun), true), (.failure(.refused), true), (.failure(.system(.noSuchProcess)), false)]
            as [(Result<Bool, AutomationError>, Bool)]) func aRestoreRemainsDueUntilItSucceedsOrTheProcessExits(restored: Result<Bool, AutomationError>, owed: Bool)
    {
        var held = AccessibilitySwitch()
        held.wrote(true, acknowledged: .success(true), launched: true)
        held.wrote(false, acknowledged: restored, launched: true)
        #expect(held.isOwed == owed)
    }

    @Test func reportsEachChangeOfServiceOnce() {
        var held = AccessibilitySwitch()
        held.wrote(true, acknowledged: .success(true), launched: true)
        expectNoDifference([true, false, false, true, true].map { held.read(served: $0) }, [false, true, false, true, false])
    }
}
