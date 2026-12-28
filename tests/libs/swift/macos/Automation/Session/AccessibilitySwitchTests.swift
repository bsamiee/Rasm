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
            (.success(true), [.enabled, .enabled], true), (.success(false), [.available, .refused], false), (.failure(.refused), [.available, .refused], false),
            (.failure(.unanswered), [.available, .available], false), (.failure(.unansweredMayHaveRun), [.unconfirmed, .unconfirmed], true),
            (.failure(.circuitOpen(retryAfter: .seconds(1))), [.available, .available], false)
        ] as [(Result<Bool, AutomationError>, [AccessibilitySwitch], Bool)]) func enablingDistinguishesRetryFromRestoration(
            acknowledged: Result<Bool, AutomationError>, beforeAndAfterLaunch: [AccessibilitySwitch], owed: Bool
        )
    {
        let states = [false, true].map { launched in
            var held = AccessibilitySwitch()
            held.wrote(true, acknowledged: acknowledged, launched: launched)
            return held
        }
        expectNoDifference(states, beforeAndAfterLaunch)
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
