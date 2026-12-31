internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DistributedNotificationCenterTests {
    @Test func aPayloadThatDoesNotDecodeLeavesTheUnreadValueAndEachObserverGoesOnce() async {
        let names: Set<Notification.Name> = [.init("tests.counted"), .init("tests.settled")]
        let ended = Recorded<Notification.Name>()
        do {
            let numbers = DistributedNotificationCenter.notifications(
                named: names, bufferingPolicy: .bufferingNewest(1), { notification in notification.userInfo?["number"] as? Int },
                observing: { name, deliver in
                    deliver(Notification(name: name, userInfo: ["number": 7]))
                    deliver(Notification(name: name))
                    return Registration { ended.append(name) }
                })
            let number = await numbers.first { _ in true }
            expectNoDifference(number, 7)
        }
        expectNoDifference(ended.elements.map(\.rawValue).sorted(), ["tests.counted", "tests.settled"])
    }

    @Test func noNameEndsAtOnceUnobserved() async {
        let numbers = DistributedNotificationCenter.notifications(
            named: [], bufferingPolicy: .unbounded, { _ in 1 },
            observing: { _, _ in
                Issue.record("Observed without a name")
                return Registration {}
            })
        let number = await numbers.first { _ in true }
        expectNoDifference(number, nil)
    }
}
