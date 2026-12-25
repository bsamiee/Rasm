internal import CasePathsCore
internal import CustomDump
internal import Testing

@testable internal import Privacy

// --- [TESTS] ---------------------------------------------------------------------------

struct PermissionTests {
    @Test(arguments: [(Permission.Status.granted, nil), (.restricted, "restricted"), (.denied, "denied"), (.notDetermined, "notDetermined")] as [(Permission.Status, String?)])
    func namesWhatAnAccessLacks(status: Permission.Status, access: String?) throws {
        let denial = Permission.camera.missing(for: status)?.reason[case: \.denied]
        let named: String? =
            switch denial?.access {
            case .restricted: "restricted"
            case .denied: "denied"
            case .notDetermined: "notDetermined"
            case nil: nil
            }
        expectNoDifference(named, access)
        expectNoDifference(denial.map(\.permission) ?? .camera, .camera)
    }
}
