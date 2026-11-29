@unsafe @preconcurrency import ApplicationServices
import CustomDump
import Privacy
import Testing

@testable import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct GrantTests {
    @Test
    func readsADisabledAccessibilityAnswerAsTheMissingGrantOnlyWhileTheSystemFindsItMissing() {
        let otherwise = ApplicationFailure(subject: "probe", reason: .refused)
        let read = ApplicationFailure(.apiDisabled, subject: "probe", process: nil) { otherwise }
        switch (AXIsProcessTrusted(), read.reason) {
            case (true, _): expectNoDifference(read, otherwise)
            case (false, .privacy(let missing)): expectNoDifference(missing, Grant.accessibility.missing)
            case (false, let reason): Issue.record("disabled Accessibility answer read as \(reason) while the system finds the grant missing")
        }
    }
}
