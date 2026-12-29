internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
internal import Synchronization
internal import UniformTypeIdentifiers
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
    private static let schedules = AsyncLock(keyedBy: String.self)
    private static let displayed = Mutex(Set<String>())

    public init?(
        presenting presentation: UNNotificationPresentationOptions = [.banner, .list, .sound], asking authorization: UNAuthorizationOptions = [.alert, .sound, .badge, .provisional],
        for bundle: Bundle = .main, bufferingPolicy: AsyncStream<Response>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) {
        switch UTType.applicationBundle.preferredFilenameExtension {
        case let suffix? where suffix == bundle.bundleURL.pathExtension: (responses, received) = AsyncStream.makeStream(bufferingPolicy: bufferingPolicy)
        default: return nil
        }
        (self.presentation, self.authorization) = (presentation, authorization)
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    deinit { received.finish() }

    // --- [SCHEDULING]

    @discardableResult public func schedule(_ wanted: [(name: String, content: UNNotificationContent, trigger: UNNotificationTrigger?)], in scope: String) async throws(HostingError) -> Bool {
        try await Self.schedules.withLock(for: scope) { () async throws(HostingError) in
            let prefix = Self.prefix(for: scope)
            let requests = wanted.map { UNNotificationRequest(identifier: prefix + $0.name, content: $0.content, trigger: $0.trigger) }
            let isAllowed = requests.isEmpty ? true : try await HostingError.catching { try await UNUserNotificationCenter.current().requestAuthorization(options: authorization) }
            try HostingError.checkCancellation()
            let before = Self.displayed.withLock(\.self)
            let entered = requests.lazy.filter { isAllowed && ($0.trigger != nil || !before.contains($0.identifier)) }
            let additions = entered.async.map { request -> (identifier: String, refusal: HostingError?) in
                do {
                    try await UNUserNotificationCenter.current().add(request)
                    return (request.identifier, nil)
                } catch { return (request.identifier, HostingError(classifying: error)) }
            }
            let outcomes = await withTaskCancellationShield {
                var outcomes: [(identifier: String, refusal: HostingError?)] = []
                await additions.forEach { outcomes.append($0) }
                return outcomes
            }
            let immediate = Set(requests.lazy.filter { isAllowed && $0.trigger == nil }.map(\.identifier)).subtracting(Self.refused(outcomes))
            Self.displayed.withLock { held in held = Self.posted(held, wanted: immediate, in: scope) }
            await Self.removeStale(keeping: Set(requests.lazy.map(\.identifier)), in: scope)
            switch HostingError(outcomes.map(\.refusal)) {
            case let refusal?: throw refusal
            case nil: return isAllowed
            }
        }
    }

    private static func prefix(for scope: String) -> String {
        let scalars = scope.precomposedStringWithCanonicalMapping.unicodeScalars
        return String(scalars.replacing("%".unicodeScalars, with: "%25".unicodeScalars).replacing(".".unicodeScalars, with: "%2E".unicodeScalars)) + "."
    }

    static func posted(_ before: Set<String>, wanted: Set<String>, in scope: String) -> Set<String> { before.subtracting(stale(before, keeping: wanted, in: scope)).union(wanted) }

    static func refused(_ outcomes: [(identifier: String, refusal: HostingError?)]) -> [String] { outcomes.compactMap { identifier, refusal in refusal.map { _ in identifier } } }

    static func stale(_ identifiers: some Sequence<String>, keeping kept: Set<String>, in scope: String) -> [String] {
        let prefix = Self.prefix(for: scope)
        return identifiers.filter { $0.utf8.starts(with: prefix.utf8) && !kept.contains($0) }
    }

    @concurrent private static func removeStale(keeping kept: Set<String>, in scope: String) async {
        let center = UNUserNotificationCenter.current()
        let pending = stale(await center.pendingNotificationRequests().lazy.map(\.identifier), keeping: kept, in: scope)
        let delivered = stale(await center.deliveredNotifications().lazy.map(\.request.identifier), keeping: kept, in: scope)
        center.removePendingNotificationRequests(withIdentifiers: pending)
        center.removeDeliveredNotifications(withIdentifiers: delivered)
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
