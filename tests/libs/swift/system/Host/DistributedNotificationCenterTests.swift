internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DistributedNotificationCenterTests {
    @Test func aNotificationThatCannotBeDecodedKeepsTheOneBeforeIt() async {
        let (counted, ended) = (Notification.Name("tests.\(UUID().uuidString)"), Notification.Name("tests.\(UUID().uuidString)"))
        let center = DistributedNotificationCenter.default()
        let numbers = DistributedNotificationCenter.notifications(named: [counted]) { notification in notification.userInfo?["number"] as? Int }
        let end = DistributedNotificationCenter.notifications(named: [ended]) { _ in () }
        center.postNotificationName(counted, object: nil, userInfo: ["number": 7], deliverImmediately: true)
        center.postNotificationName(counted, object: nil, userInfo: nil, deliverImmediately: true)
        center.postNotificationName(ended, object: nil, userInfo: nil, deliverImmediately: true)
        _ = await end.first { _ in true }
        let kept = await numbers.first { _ in true }
        expectNoDifference(kept, 7)
    }
}
