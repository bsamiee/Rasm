internal import CustomDump
internal import Privacy
internal import Testing

@testable internal import PrivacyUI

// --- [TESTS] ---------------------------------------------------------------------------

struct PermissionAccessTests {
    @Test func celebratesAccessThatArrivesAndNeverAccessHeldBefore() {
        let follow = { (statuses: [Permission.Status]) in statuses.reduce(nil as PermissionAccess?) { access, status in .next(after: access, status) } }
        expectNoDifference(follow([.granted, .granted]), .held)
        expectNoDifference(follow([.notDetermined, .granted, .granted]), .gained)
        expectNoDifference(follow([.granted, .denied]), .refused)
    }

    @Test func sendsAPersonToSystemSettingsAfterAQuestionWithoutAnAnswer() {
        expectNoDifference(PermissionAccess.next(after: .asking, .notDetermined), .asking)
        expectNoDifference(PermissionAccess.settled(.notDetermined), .refused)
        expectNoDifference(PermissionAccess.next(after: .refused, .notDetermined), .refused)
        expectNoDifference(PermissionAccess.settled(.granted), .gained)
    }
}
