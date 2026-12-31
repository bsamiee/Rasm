internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
public import Foundation
internal import MemberwiseInit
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

    @MemberwiseInit(.public) public struct Configuration: Sendable {
        public var presenting: UNNotificationPresentationOptions = [.banner, .list, .sound]
        public var asking: UNAuthorizationOptions? = [.alert, .sound, .badge, .provisional]
        public var bufferingPolicy: AsyncStream<Response>.Continuation.BufferingPolicy = .bufferingNewest(64)
        public var openSettings: (@Sendable (UNNotification?) -> Void)? = nil
    }

    struct Center: Sendable {
        let requestAuthorization: @Sendable (UNAuthorizationOptions) async throws(any Error) -> Bool
        let authorizationStatus: @Sendable () async -> UNAuthorizationStatus
        let add: @Sendable (UNNotificationRequest) async throws(any Error) -> Void
        let pending: @Sendable () async -> [String]
        let delivered: @Sendable () async -> [(identifier: String, date: Date)]
        let removePending: @Sendable ([String]) -> Void
        let removeDelivered: @Sendable ([String]) -> Void

        static let current = Self(
            requestAuthorization: { try await UNUserNotificationCenter.current().requestAuthorization(options: $0) },
            authorizationStatus: { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus },
            add: { try await UNUserNotificationCenter.current().add($0) },
            pending: { await UNUserNotificationCenter.current().pendingNotificationRequests().map(\.identifier) },
            delivered: { await UNUserNotificationCenter.current().deliveredNotifications().map { ($0.request.identifier, $0.date) } },
            removePending: { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0) },
            removeDelivered: { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0) })
    }

    public let responses: AsyncStream<Response>
    private let received: AsyncStream<Response>.Continuation
    private let configuration: Configuration
    private let center: Center
    private let schedules = AsyncLock(keyedBy: String.self)
    private let displayed = Mutex<[String: Set<String>]>([:])

    public convenience init?(_ configuration: Configuration = .init(), categories: Set<UNNotificationCategory> = [], for bundle: Bundle = .main) {
        switch UTType.applicationBundle.preferredFilenameExtension {
        case let suffix? where suffix == bundle.bundleURL.pathExtension:
            self.init(center: .current, configuration)
            UNUserNotificationCenter.current().setNotificationCategories(categories)
            UNUserNotificationCenter.current().delegate = self
        default: return nil
        }
    }

    init(center: Center, _ configuration: Configuration = .init()) {
        (self.center, self.configuration) = (center, configuration)
        (responses, received) = AsyncStream.makeStream(bufferingPolicy: configuration.bufferingPolicy)
        super.init()
    }

    deinit { received.finish() }

    // --- [SCHEDULING]

    @discardableResult public func schedule(
        _ wanted: [(name: String, content: UNNotificationContent, trigger: UNNotificationTrigger?)], in scope: String,
        keepingDelivered keep: (@Sendable (_ identifier: String, _ date: Date) -> Bool)? = nil
    ) async throws(HostingError) -> Bool {
        let prefix = Self.prefix(for: scope)
        return try await schedules.withLock(for: prefix) { () async throws(HostingError) in
            let requests = wanted.reversed().uniqued(on: { $0.name }).reversed().map { entry in
                UNNotificationRequest(identifier: prefix + entry.name, content: entry.content, trigger: entry.trigger)
            }
            let allowed = requests.isEmpty ? true : try await authorized()
            try HostingError.checkCancellation()
            return try await withTaskCancellationShield { () async throws(HostingError) in
                let before = displayed.withLock { displayed in displayed[prefix] ?? [] }
                let additions = requests.filter { request in allowed && (request.trigger != nil || !before.contains(request.identifier)) }
                var outcomes: [(identifier: String, refusal: HostingError?)] = []
                await additions.async.forEach { request in
                    let refusal = await add(request)
                    outcomes.append((request.identifier, refusal))
                }
                let immediate = Set(requests.lazy.filter { request in allowed && request.trigger == nil }.map { request in request.identifier }).subtracting(Self.refused(outcomes))
                displayed.withLock { displayed in displayed[prefix] = immediate.isEmpty ? nil : immediate }
                let pending = immediate.union(requests.lazy.filter { request in request.trigger != nil }.map { request in request.identifier })
                withdraw(Self.stale(await center.pending(), keeping: pending, withPrefix: prefix), by: center.removePending)
                let identifiers = Set(requests.lazy.map { request in request.identifier })
                await withdrawDelivered(withPrefix: prefix, keeping: keep ?? { identifier, _ in identifiers.contains(identifier) })
                try HostingError(outcomes.map { outcome in outcome.refusal })?.raise()
                return allowed
            }
        }
    }

    public func removeDelivered(in scope: String, through date: Date) async throws(HostingError) {
        let prefix = Self.prefix(for: scope)
        try await schedules.withLock(for: prefix) { () async throws(HostingError) in
            await withTaskCancellationShield { await withdrawDelivered(withPrefix: prefix) { _, delivered in delivered > date } }
        }
    }

    private func add(_ request: UNNotificationRequest) async -> HostingError? {
        await HostingError.failure { () async throws(HostingError) in try await HostingError.catching { try await center.add(request) } }
    }

    private func authorized() async throws(HostingError) -> Bool {
        switch configuration.asking {
        case let options?: return try await HostingError.catching { try await center.requestAuthorization(options) }
        case nil:
            return switch await center.authorizationStatus() {
            case .authorized, .provisional: true
            case .denied, .notDetermined: false
            @unknown default: false
            }
        }
    }

    private static func prefix(for scope: String) -> String {
        let scalars = scope.precomposedStringWithCanonicalMapping.unicodeScalars
        return String(scalars.replacing("%".unicodeScalars, with: "%25".unicodeScalars).replacing(".".unicodeScalars, with: "%2E".unicodeScalars)) + "."
    }

    static func refused(_ outcomes: [(identifier: String, refusal: HostingError?)]) -> [String] { outcomes.compactMap { identifier, refusal in refusal.map { _ in identifier } } }

    static func stale(_ identifiers: some Sequence<String>, keeping kept: Set<String>, withPrefix prefix: String) -> [String] {
        identifiers.filter { $0.utf8.starts(with: prefix.utf8) && !kept.contains($0) }
    }

    private func withdrawDelivered(withPrefix prefix: String, keeping keep: @Sendable (String, Date) -> Bool) async {
        let obsolete = await center.delivered().filter { identifier, date in identifier.utf8.starts(with: prefix.utf8) && !keep(identifier, date) }
        withdraw(obsolete.map { $0.identifier }, by: center.removeDelivered)
    }

    private func withdraw(_ identifiers: [String], by remove: ([String]) -> Void) {
        switch identifiers {
        case []: ()
        default: remove(identifiers)
        }
    }

    // --- [RESPONSES]

    static func receive(_ request: UNNotificationRequest, actionIdentifier: String, text: String?, into responses: AsyncStream<Response>.Continuation, completion: () -> Void) {
        let action: Response.Action =
            switch (actionIdentifier, text) {
            case (UNNotificationDefaultActionIdentifier, _): .opened
            case (UNNotificationDismissActionIdentifier, _): .dismissed
            case (let identifier, let answer?): .answered(identifier, text: answer)
            case (let identifier, nil): .chosen(identifier)
            }
        let information = request.content.userInfo.compactMap { key, value -> (String, String)? in
            (key as? String).flatMap { name in (value as? String).map { (name, $0) } }
        }
        responses.yield(Response(identifier: request.identifier, category: request.content.categoryIdentifier, information: Dictionary(information) { _, last in last }, action: action))
        completion()
    }
}

extension NotificationDelivery: UNUserNotificationCenterDelegate {
    public func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification, withCompletionHandler present: @escaping (UNNotificationPresentationOptions) -> Void) {
        present(configuration.presenting)
    }

    public func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler finish: @escaping () -> Void) {
        Self.receive(response.notification.request, actionIdentifier: response.actionIdentifier, text: (response as? UNTextInputNotificationResponse)?.userText, into: received, completion: finish)
    }

    public func userNotificationCenter(_: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) { configuration.openSettings?(notification) }
}
