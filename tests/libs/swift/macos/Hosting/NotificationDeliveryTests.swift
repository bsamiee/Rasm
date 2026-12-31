internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing
internal import UserNotifications

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private let answers: [(action: String, text: String?, read: NotificationDelivery.Response.Action)] = [
    (UNNotificationDefaultActionIdentifier, nil, .opened), (UNNotificationDismissActionIdentifier, nil, .dismissed), ("later", nil, .chosen("later")),
    ("reply", "soon", .answered("reply", text: "soon"))
]

private final class Notifications: Sendable {
    struct State: Sendable {
        var status = UNAuthorizationStatus.authorized
        var answer: Result<Bool, Refusal> = .success(true)
        var refused: Set<String> = []
        var pending: [String] = []
        var delivered: [(identifier: String, date: Date)] = []
        var log: [String] = []
    }

    let state = Mutex(State())

    var center: NotificationDelivery.Center {
        NotificationDelivery.Center(
            requestAuthorization: { [self] _ in
                try state.withLock { held in
                    held.log.append("ask")
                    return held.answer
                }.get()
            }, authorizationStatus: { [self] in state.withLock(\.status) }, add: add(_:), pending: { [self] in state.withLock(\.pending) }, delivered: { [self] in state.withLock(\.delivered) },
            removePending: { [self] identifiers in state.withLock { $0.log.append("cancel \(identifiers.joined(separator: " "))") } },
            removeDelivered: { [self] identifiers in state.withLock { $0.log.append("remove \(identifiers.joined(separator: " "))") } })
    }

    func log(of operation: () async throws -> Void) async rethrows -> [String] {
        state.withLock { $0.log = [] }
        try await operation()
        return state.withLock(\.log)
    }

    private func add(_ request: UNNotificationRequest) throws {
        let answer: Result<Void, Refusal> = state.withLock { held in
            let timing = (request.trigger as? UNTimeIntervalNotificationTrigger).map { " after \($0.timeInterval)" } ?? ""
            held.log.append("add \(request.identifier) \(request.content.title)\(timing)")
            return held.refused.contains(request.identifier) ? .failure(Refusal(request.identifier)) : .success(())
        }
        try answer.get()
    }
}

private func notices(_ titles: String..., after delay: TimeInterval? = nil) -> [(name: String, content: UNNotificationContent, trigger: UNNotificationTrigger?)] {
    titles.map { title in
        let content = UNMutableNotificationContent()
        content.title = title
        return (title.lowercased(), content, delay.map { delay in UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false) })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct NotificationDeliveryTests {
    private let notifications: Notifications
    private let delivery: NotificationDelivery

    init() {
        notifications = Notifications()
        delivery = NotificationDelivery(center: notifications.center)
    }

    // --- [SCHEDULING]

    @Test func aRefusedNoticeIsSentAgainAndAShownOneIsNot() async throws {
        let wanted = notices("A", "B") + notices("C", after: 60)
        notifications.state.withLock { $0.refused = ["sign-in.b"] }
        let first = try await notifications.log {
            let failure = try await #require(throws: HostingError.self) { try await delivery.schedule(wanted, in: "sign-in") }
            expectNoDifference(failure[case: \.source] as? Refusal, Refusal("sign-in.b"))
        }
        expectNoDifference(first, ["ask", "add sign-in.a A", "add sign-in.b B", "add sign-in.c C after 60.0"])
        notifications.state.withLock { $0.refused = [] }
        let second = try await notifications.log { try await delivery.schedule(wanted, in: "sign-in") }
        expectNoDifference(second, ["ask", "add sign-in.b B", "add sign-in.c C after 60.0"])
    }

    @Test(arguments: [(Result<Bool, Refusal>.failure(Refusal("ask")), ["ask"]), (.success(false), ["ask", "add sign-in.a A"])]) func onlyADenialForgetsWhatWasShown(
        answer: Result<Bool, Refusal>, log: [String]
    ) async throws {
        try await delivery.schedule(notices("A"), in: "sign-in")
        notifications.state.withLock { $0.answer = answer }
        switch answer {
        case .failure: await #expect(throws: HostingError.self) { try await delivery.schedule(notices("A"), in: "sign-in") }
        case .success(let allowed):
            let result = try await delivery.schedule(notices("A"), in: "sign-in")
            #expect(result == allowed)
        }
        notifications.state.withLock { $0.answer = .success(true) }
        let repeated = try await notifications.log { try await delivery.schedule(notices("A"), in: "sign-in") }
        expectNoDifference(repeated, log)
    }

    @Test func aTimedNoticeReplacesAShownOneWhichThenShowsAgain() async throws {
        try await delivery.schedule(notices("A"), in: "limit")
        notifications.state.withLock { $0.refused = ["limit.a"] }
        await #expect(throws: HostingError.self) { try await delivery.schedule(notices("A", after: 60), in: "limit") }
        notifications.state.withLock { $0.refused = [] }
        let shown = try await notifications.log { try await delivery.schedule(notices("A"), in: "limit") }
        expectNoDifference(shown, ["ask", "add limit.a A"])
    }

    @Test func theLastOfTwoNoticesWithOneNameIsSent() async throws {
        let repeated = notices("First", "Peer") + notices("Second").map { notice in (name: "first", content: notice.content, trigger: notice.trigger) }
        let sent = try await notifications.log { try await delivery.schedule(repeated, in: "limit") }
        expectNoDifference(sent, ["ask", "add limit.peer Peer", "add limit.first Second"])
    }

    @Test func aRefusedImmediateReplacementWithdrawsTheOldTrigger() async throws {
        try await delivery.schedule(notices("C", after: 60), in: "limit")
        notifications.state.withLock { state in
            state.pending = ["limit.c", "other.c"]
            state.refused = ["limit.c"]
        }
        let failed = await notifications.log { await #expect(throws: HostingError.self) { try await delivery.schedule(notices("C"), in: "limit") } }
        expectNoDifference(failed, ["ask", "add limit.c C", "cancel limit.c"])
        notifications.state.withLock { $0.refused = [] }
        let retry = try await notifications.log { try await delivery.schedule(notices("C"), in: "limit") }
        expectNoDifference(retry, ["ask", "add limit.c C"])
    }

    @Test func aScopeWithNothingLeftIsClearedWithoutAsking() async throws {
        notifications.state.withLock { held in
            held.pending = ["sign-in.a", "sign-in-help.a", "limit.a"]
            held.delivered = [("sign-in.b", .distantPast), ("limit.b", .distantPast)]
        }
        let cleared = try await notifications.log { try await delivery.schedule([], in: "sign-in") }
        expectNoDifference(cleared, ["cancel sign-in.a", "remove sign-in.b"])
    }

    @Test func scopesThatReadAlikeStayApart() async throws {
        let log = try await notifications.log {
            try await delivery.schedule(notices("X"), in: "a.b")
            try await delivery.schedule(notices("X"), in: "a%2Eb")
            try await delivery.schedule(notices("X"), in: "cafe\u{301}")
            try await delivery.schedule(notices("X"), in: "café")
        }
        expectNoDifference(log, ["ask", "add a%2Eb.x X", "ask", "add a%252Eb.x X", "ask", "add café.x X", "ask"])
    }

    @Test(
        arguments: [(nil, .notDetermined, []), (nil, .denied, []), (nil, .authorized, ["add limit.a A"]), (nil, .provisional, ["add limit.a A"]), ([], .denied, ["ask", "add limit.a A"])]
            as [(UNAuthorizationOptions?, UNAuthorizationStatus, [String])]) func aDeliveryToldNotToAskFollowsTheAnswerAlreadyGiven(
            asking: UNAuthorizationOptions?, status: UNAuthorizationStatus, log: [String]
        ) async throws
    {
        notifications.state.withLock { $0.status = status }
        let delivery = NotificationDelivery(center: notifications.center, .init(asking: asking))
        let sent = try await notifications.log { try await delivery.schedule(notices("A"), in: "limit") }
        expectNoDifference(sent, log)
    }

    @Test func readNoticesLeaveThroughTheirDate() async throws {
        let read = Date.testEpoch
        notifications.state.withLock { $0.delivered = [("limit.a", read - 1), ("limit.b", read), ("limit.c", read + 1), ("sign-in.a", read - 1)] }
        let removed = try await notifications.log { try await delivery.removeDelivered(in: "limit", through: read) }
        expectNoDifference(removed, ["remove limit.a limit.b"])
    }

    // --- [RESPONSES]

    @Test(arguments: answers) func aResponseReachesItsReaderBeforeItsCompletion(action: String, text: String?, read: NotificationDelivery.Response.Action) async {
        let (responses, received) = AsyncStream<NotificationDelivery.Response>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = "usage"
        content.userInfo = ["account": "ada", "count": 3]
        await confirmation { completed in
            NotificationDelivery.receive(UNNotificationRequest(identifier: "limit.a", content: content, trigger: nil), actionIdentifier: action, text: text, into: received) {
                completed()
                received.finish()
            }
        }
        let response = await responses.first { _ in true }
        expectNoDifference(response, .init(identifier: "limit.a", category: "usage", information: ["account": "ada"], action: read))
    }

    @Test func waitingResponsesKeepTheNewestSixtyFourByDefault() async {
        let (responses, received) = AsyncStream<NotificationDelivery.Response>.makeStream(bufferingPolicy: NotificationDelivery.Configuration().bufferingPolicy)
        await confirmation(expectedCount: 65) { completed in
            (0...64).forEach { index in
                let request = UNNotificationRequest(identifier: String(index), content: UNMutableNotificationContent(), trigger: nil)
                NotificationDelivery.receive(request, actionIdentifier: UNNotificationDefaultActionIdentifier, text: nil, into: received) { completed() }
            }
            received.finish()
        }
        let ids = await Array(responses.map(\.identifier))
        expectNoDifference(ids, (1...64).map { String($0) })
    }

    @Test func aFinishedResponseStreamStillCompletesDelivery() async {
        let (responses, received) = AsyncStream<NotificationDelivery.Response>.makeStream()
        received.finish()
        let request = UNNotificationRequest(identifier: "limit.a", content: UNMutableNotificationContent(), trigger: nil)
        await confirmation { completed in NotificationDelivery.receive(request, actionIdentifier: UNNotificationDefaultActionIdentifier, text: nil, into: received) { completed() } }
        let response = await responses.first { _ in true }
        #expect(response == nil)
    }

    @Test(.temporaryFolder) func aProgramOutsideAnApplicationBundleDeliversNothing() throws {
        let url = try TemporaryFolder.current.url.appending(component: "Probe.bundle", directoryHint: .isDirectory)
        let contents = url.appending(component: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(["CFBundleIdentifier": "com.example.probe", "CFBundlePackageType": "BNDL"]).write(to: contents.appending(component: "Info.plist"))
        let bundle = try #require(Bundle(url: url))
        #expect(NotificationDelivery(for: bundle) == nil)
    }
}
