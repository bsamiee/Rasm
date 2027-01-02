internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Privacy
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
    enum Operation: Equatable, Sendable {
        case add(String, String, after: TimeInterval? = nil)
        case cancel([String])
        case remove([String])
    }

    struct State: Sendable {
        var status = UNAuthorizationStatus.authorized
        var refused: Set<String> = []
        var pending: [NotificationDelivery.Notice] = []
        var delivered: [NotificationDelivery.Notice] = []
        var log: [Operation] = []
        var levels: [UNNotificationInterruptionLevel] = []
    }

    let state = Mutex(State())

    var center: NotificationDelivery.Center {
        NotificationDelivery.Center(
            delivery: { [self] in Permission.Delivery(authorization: state.withLock(\.status), alert: .enabled, sound: .enabled, badge: .enabled, center: .enabled) }, add: add(_:),
            pending: { [self] in state.withLock(\.pending) }, delivered: { [self] in state.withLock(\.delivered) },
            removePending: { [self] identifiers in state.withLock { $0.log.append(.cancel(identifiers)) } },
            removeDelivered: { [self] identifiers in state.withLock { $0.log.append(.remove(identifiers)) } })
    }

    func log(of operation: () async throws -> Void) async rethrows -> [Operation] {
        state.withLock { $0.log = [] }
        try await operation()
        return state.withLock(\.log)
    }

    private func add(_ request: UNNotificationRequest) throws {
        try state.withLock { held in
            held.levels.append(request.content.interruptionLevel)
            let trigger = request.trigger as? UNTimeIntervalNotificationTrigger
            held.log.append(.add(request.identifier, request.content.title, after: trigger?.timeInterval))
            try Refusal.require(!held.refused.contains(request.identifier), Refusal(request.identifier))
        }
    }
}

private func identifier(_ scope: String, _ name: String) -> String { NotificationDelivery.identifier(of: name, in: scope) }

private func notice(_ scope: String, _ name: String, at date: Date = .distantPast) -> NotificationDelivery.Notice { .init(identifier(scope, name), scope: scope, date: date) }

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

    @Test(arguments: [(.passive, .passive), (.active, .active), (.timeSensitive, .active), (.critical, .active)] as [(UNNotificationInterruptionLevel, UNNotificationInterruptionLevel)])
    func onlyDisallowedInterruptionsFallBack(requested: UNNotificationInterruptionLevel, actual: UNNotificationInterruptionLevel) async throws {
        let content = UNMutableNotificationContent()
        content.interruptionLevel = requested
        try await delivery.schedule([("message", content, nil)], in: "messages")
        expectNoDifference(notifications.state.withLock(\.levels), [actual])
    }

    @Test func occurrenceNamesCannotCollideAcrossScopes() { #expect(identifier("a\u{1F}b", "c") != identifier("a", "b\u{1F}c")) }

    @Test func aRefusedNoticeIsSentAgainAndAShownOneIsNot() async throws {
        let wanted = notices("A", "B") + notices("C", after: 60)
        notifications.state.withLock { $0.refused = [identifier("sign-in", "b")] }
        let first = try await notifications.log {
            let failure = try await #require(throws: HostingError.self) { try await delivery.schedule(wanted, in: "sign-in") }
            expectNoDifference(failure[case: \.source] as? Refusal, Refusal(identifier("sign-in", "b")))
        }
        expectNoDifference(first, [.add(identifier("sign-in", "a"), "A"), .add(identifier("sign-in", "b"), "B"), .add(identifier("sign-in", "c"), "C", after: 60)])
        notifications.state.withLock { $0.refused = [] }
        let second = try await notifications.log { try await delivery.schedule(wanted, in: "sign-in") }
        expectNoDifference(second, [.add(identifier("sign-in", "b"), "B"), .add(identifier("sign-in", "c"), "C", after: 60)])
    }

    @Test func aChangedDeviceReadingReplacesThePreviousValue() async throws {
        let current = NotificationDelivery(center: notifications.center, .init(replacesChangedContent: true))
        let content = UNMutableNotificationContent()
        content.title = "Charging"
        try await current.schedule([("device", content, nil)], in: "battery")
        content.title = "Charged"
        let sent = try await notifications.log { try await current.schedule([("device", content, nil)], in: "battery") }
        expectNoDifference(sent, [.add(identifier("battery", "device"), "Charged")])
    }

    @Test func aDenialForgetsWhatWasShown() async throws {
        let wanted = notices("A")
        try await delivery.schedule(wanted, in: "sign-in")
        notifications.state.withLock { $0.status = .denied }
        let isAllowed = try await delivery.schedule(wanted, in: "sign-in")
        #expect(!isAllowed)
        notifications.state.withLock { $0.status = .authorized }
        let repeated = try await notifications.log { try await delivery.schedule(wanted, in: "sign-in") }
        expectNoDifference(repeated, [.add(identifier("sign-in", "a"), "A")])
    }

    @Test func aTimedNoticeReplacesAShownOneWhichThenShowsAgain() async throws {
        try await delivery.schedule(notices("A"), in: "limit")
        notifications.state.withLock { $0.refused = [identifier("limit", "a")] }
        await #expect(throws: HostingError.self) { try await delivery.schedule(notices("A", after: 60), in: "limit") }
        notifications.state.withLock { $0.refused = [] }
        let shown = try await notifications.log { try await delivery.schedule(notices("A"), in: "limit") }
        expectNoDifference(shown, [.add(identifier("limit", "a"), "A")])
    }

    @Test func theLastOfTwoNoticesWithOneNameIsSent() async throws {
        let repeated = notices("First", "Peer") + notices("Second").map { notice in (name: "first", content: notice.content, trigger: notice.trigger) }
        let sent = try await notifications.log { try await delivery.schedule(repeated, in: "limit") }
        expectNoDifference(sent, [.add(identifier("limit", "peer"), "Peer"), .add(identifier("limit", "first"), "Second")])
    }

    @Test func aRefusedImmediateReplacementWithdrawsTheOldTrigger() async throws {
        try await delivery.schedule(notices("C", after: 60), in: "limit")
        notifications.state.withLock { state in
            state.pending = [notice("limit", "c"), notice("other", "c")]
            state.refused = [identifier("limit", "c")]
        }
        let failed = await notifications.log { await #expect(throws: HostingError.self) { try await delivery.schedule(notices("C"), in: "limit") } }
        expectNoDifference(failed, [.add(identifier("limit", "c"), "C"), .cancel([identifier("limit", "c")])])
        notifications.state.withLock { $0.refused = [] }
        let retry = try await notifications.log { try await delivery.schedule(notices("C"), in: "limit") }
        expectNoDifference(retry, [.add(identifier("limit", "c"), "C")])
    }

    @Test func aScopeWithNothingLeftIsCleared() async throws {
        notifications.state.withLock { held in
            held.pending = [notice("sign-in", "a"), notice("sign-in-help", "a"), notice("limit", "a")]
            held.delivered = [notice("sign-in", "b"), notice("limit", "b")]
        }
        let cleared = try await notifications.log { try await delivery.schedule([], in: "sign-in") }
        expectNoDifference(cleared, [.cancel([identifier("sign-in", "a")]), .remove([identifier("sign-in", "b")])])
    }

    @Test func scopesThatReadAlikeStayApart() async throws {
        let log = try await notifications.log {
            let scopes = ["a.b", "a%2Eb", "cafe\u{301}", "café"]
            let allowed = try await scopes.async.allSatisfy { scope in try await delivery.schedule(notices("X"), in: scope) }
            #expect(allowed)
        }
        expectNoDifference(log, [.add(identifier("a.b", "x"), "X"), .add(identifier("a%2Eb", "x"), "X"), .add(identifier("café", "x"), "X")])
    }

    @Test(
        arguments: [(.notDetermined, []), (.denied, []), (.authorized, [.add(identifier("limit", "a"), "A")]), (.provisional, [.add(identifier("limit", "a"), "A")])]
            as [(UNAuthorizationStatus, [Notifications.Operation])]) private func aNoticeFollowsTheAnswerAlreadyGiven(status: UNAuthorizationStatus, log: [Notifications.Operation]) async throws
    {
        notifications.state.withLock { $0.status = status }
        let sent = try await notifications.log { try await delivery.schedule(notices("A"), in: "limit") }
        expectNoDifference(sent, log)
    }

    @Test func aRefusalWithdrawsWhatWasScheduledBeforeIt() async throws {
        notifications.state.withLock { held in (held.status, held.pending) = (.denied, [notice("limit", "a"), notice("sign-in", "a")]) }
        let sent = try await notifications.log { try await delivery.schedule(notices("A", after: 60), in: "limit") }
        expectNoDifference(sent, [.cancel([identifier("limit", "a")])])
    }

    @Test func readNoticesLeaveThroughTheirDate() async throws {
        let read = Date.testEpoch
        notifications.state.withLock { $0.delivered = [notice("limit", "a", at: read - 1), notice("limit", "b", at: read), notice("limit", "c", at: read + 1), notice("sign-in", "a", at: read - 1)] }
        let removed = try await notifications.log { try await delivery.removeDelivered(in: "limit", through: read) }
        expectNoDifference(removed, [.remove([identifier("limit", "a"), identifier("limit", "b")])])
    }

    // --- [RESPONSES]

    @Test(arguments: answers) func aResponsePreservesItsActionAndText(action: String, text: String?, read: NotificationDelivery.Response.Action) {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = "usage"
        content.userInfo = ["account": "ada", "count": 3]
        let response = NotificationDelivery.response(to: UNNotificationRequest(identifier: "a", content: content, trigger: nil), actionIdentifier: action, text: text)
        expectNoDifference(response, .init(scope: nil, category: "usage", information: ["account": "ada"], action: read))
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
