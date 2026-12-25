internal import Encoding
public import Foundation
internal import Synchronization
public import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

public final class NotificationDelivery: NSObject, Sendable {
    public struct Response: Hashable, Sendable {
        public enum Action: Hashable, Sendable {
            case opened
            case dismissed
            case chosen(String)
            case answered(String, text: String)
        }

        public let identifier: String
        public let category: String
        public let information: [String: String]
        public let action: Action
    }

    public let responses: AsyncStream<Response>
    private let received: AsyncStream<Response>.Continuation
    private let presentation: UNNotificationPresentationOptions
    private let authorization: UNAuthorizationOptions
    private let posted = Mutex(Set<String>())

    public init?(
        presenting presentation: UNNotificationPresentationOptions = [.banner, .list, .sound], asking authorization: UNAuthorizationOptions = [.alert, .sound, .badge, .provisional],
        for bundle: Bundle = .main
    ) {
        switch bundle.bundleURL.pathExtension {
        case "app": ()
        case _: return nil
        }
        (responses, received) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        (self.presentation, self.authorization) = (presentation, authorization)
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    // --- [SCHEDULING]

    @discardableResult public func schedule(_ wanted: [(name: String, content: UNNotificationContent, trigger: UNNotificationTrigger?)], in scope: String) async throws(HostingError) -> Bool {
        let requests = wanted.map { entry in UNNotificationRequest(identifier: "\(scope).\(entry.name)", content: entry.content, trigger: entry.trigger) }
        let kept = Set(requests.map(\.identifier))
        let immediate = Set(requests.filter { request in request.trigger == nil }.map(\.identifier))
        let isAllowed = requests.isEmpty ? true : try await isAuthorized()
        let before = posted.withLock { held in exchange(&held, with: Self.posted(held, wanted: isAllowed ? immediate : [], in: scope)) }
        let entered = isAllowed ? requests.filter { request in !before.contains(request.identifier) } : []
        let outcomes = await add(entered).prefix(entered.count).reduce(into: [(identifier: String, refusal: HostingError?)]()) { outcomes, outcome in outcomes.append(outcome) }
        posted.withLock { held in held.subtract(Self.refused(outcomes)) }
        let pending: [String] = await withCheckedContinuation { identifiers in
            UNUserNotificationCenter.current().getPendingNotificationRequests { pending in identifiers.resume(returning: pending.map(\.identifier)) }
        }
        let delivered: [String] = await withCheckedContinuation { identifiers in
            UNUserNotificationCenter.current().getDeliveredNotifications { delivered in identifiers.resume(returning: delivered.map(\.request.identifier)) }
        }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: Self.stale(pending, keeping: kept, in: scope))
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Self.stale(delivered, keeping: kept, in: scope))
        switch HostingError(outcomes.map(\.refusal)) {
        case let refusal?: throw refusal
        case nil: return isAllowed
        }
    }

    static func posted(_ before: Set<String>, wanted: Set<String>, in scope: String) -> Set<String> { before.subtracting(stale(Array(before), keeping: wanted, in: scope)).union(wanted) }

    static func refused(_ outcomes: [(identifier: String, refusal: HostingError?)]) -> [String] { outcomes.filter { outcome in outcome.refusal != nil }.map(\.identifier) }

    static func stale(_ identifiers: [String], keeping kept: Set<String>, in scope: String) -> [String] {
        identifiers.filter { identifier in identifier.hasPrefix("\(scope).") && !kept.contains(identifier) }
    }

    private func isAuthorized() async throws(HostingError) -> Bool {
        let answer: Result<Bool, HostingError> = await withCheckedContinuation { answered in
            UNUserNotificationCenter.current().requestAuthorization(options: authorization) { isGranted, error in
                answered.resume(returning: error.map { error in .failure(HostingError(classifying: error)) } ?? .success(isGranted))
            }
        }
        return try answer.get()
    }

    private func add(_ requests: [UNNotificationRequest]) -> AsyncStream<(identifier: String, refusal: HostingError?)> {
        let (outcomes, added) = AsyncStream<(identifier: String, refusal: HostingError?)>.makeStream()
        requests.forEach { request in
            let identifier = request.identifier
            UNUserNotificationCenter.current().add(request) { error in added.yield((identifier, error.map(HostingError.init(classifying:)))) }
        }
        return outcomes
    }
}

extension NotificationDelivery.Response {
    fileprivate init(_ response: UNNotificationResponse) {
        let request = response.notification.request
        let action: Action =
            switch (response.actionIdentifier, response as? UNTextInputNotificationResponse) {
            case (UNNotificationDefaultActionIdentifier, _): .opened
            case (UNNotificationDismissActionIdentifier, _): .dismissed
            case (let identifier, let answer?): .answered(identifier, text: answer.userText)
            case (let identifier, nil): .chosen(identifier)
            }
        self.init(identifier: request.identifier, category: request.content.categoryIdentifier, information: request.content.userInfo as? [String: String] ?? [:], action: action)
    }
}

extension NotificationDelivery: UNUserNotificationCenterDelegate {
    public func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification, withCompletionHandler present: @escaping (UNNotificationPresentationOptions) -> Void) {
        present(presentation)
    }

    public func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler finish: @escaping () -> Void) {
        received.yield(Response(response))
        finish()
    }
}
