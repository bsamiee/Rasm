internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct AccessibilitySwitch: Sendable {
    private(set) var isSettled = false
    private(set) var isOwed = false
    private(set) var isServed = false

    mutating func launched() { isSettled = isServed }

    mutating func wrote(_ enabled: Bool, acknowledged: Result<Bool, AutomationError>, launched: Bool) {
        (isSettled, isOwed, isServed) =
            switch (enabled, acknowledged) {
            case (true, .success(true)): (true, true, true)
            case (true, .failure(.unanswered)), (true, .failure(.unansweredMayHaveRun)): (false, true, isServed)
            case (true, .success(false)), (true, .failure): (launched, true, isServed)
            case (false, .success), (false, .failure(.system(.noSuchProcess))): (false, false, false)
            case (false, .failure): (isSettled, isOwed, isServed)
            }
    }

    mutating func read(served: Bool) -> Bool {
        defer { isServed = served }
        return served != isServed
    }
}
