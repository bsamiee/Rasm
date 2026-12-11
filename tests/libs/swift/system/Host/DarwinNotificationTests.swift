internal import CustomDump
internal import Errors
internal import Foundation
internal import Host
internal import Testing
internal import notify

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct DarwinNotificationTests {
    @Test
    func derivesNotifyStatusDescriptionsFromCodes() {
        let invalid = NotifyStatus(UInt32(bitPattern: NOTIFY_STATUS_INVALID_NAME))
        expectNoDifference(invalid.errorCode, Int(NOTIFY_STATUS_INVALID_NAME))
        expectNoDifference(invalid.errorDescription, invalid.name)
        expectNoDifference(invalid.name, "invalid name")
        expectNoDifference(NotifyStatus(9999).name, "9999")
    }
}
