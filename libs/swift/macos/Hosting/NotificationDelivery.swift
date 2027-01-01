internal import Algorithms
internal import AsyncAlgorithms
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

        public func name(in scope: String) -> String? {
            let prefix = NotificationDelivery.prefix(for: scope).utf8
            return identifier.utf8.starts(with: prefix) ? String(decoding: identifier.utf8.dropFirst(prefix.count), as: UTF8.self) : nil
        }
    }

    @MemberwiseInit(.public) public struct Configuration: Sendable {
        public var presenting: UNNotificationPresentationOptions = [.banner, .list, .sound]
        public var asking: UNAuthorizationOptions? = [.alert, .sound, .badge, .provisional]
        public var bufferingPolicy: AsyncStream<Response>.Continuation.BufferingPolicy = .bufferingNewest(64)
        public var openSettings: (@Sendable (UNNotification?) -> Void)? = nil
        public var foreground: (@Sendable (UNNotification) -> UNNotificationPresentationOptions)? = nil
        public var suppressDelivered = false
    }

    struct Center: Sendable {
        static let current = Self(
            requestAuthorization: { try await UNUserNotificationCenter.current().requestAuthorization(options: $0) },
            authorizationStatus: { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }, add: { try await UNUserNotificationCenter.current().add($0) },
            pending: { await UNUserNotificationCenter.current().pendingNotificationRequests().map(\.identifier) },
            delivered: { await UNUserNotificationCenter.current().deliveredNotifications().map { ($0.request.identifier, $0.date) } },
            removePending: { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0) },
            removeDelivered: { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0) })

        let requestAuthorization: @Sendable (UNAuthorizationOptions) async throws(any Error) -> Bool
        let authorizationStatus: @Sendable () async -> UNAuthorizationStatus
        let add: @Sendable (UNNotificationRequest) async throws(any Error) -> Void
        let pending: @Sendable () async -> [String]
        let delivered: @Sendable () async -> [(identifier: String, date: Date)]
        let removePending: @Sendable ([String]) -> Void
        let removeDelivered: @Sendable ([String]) -> Void
    }

    private struct History: Sendable {
        var displayed: Set<String> = []
        var observed: [String: Date] = [:]

        var isEmpty: Bool { displayed.isEmpty && observed.isEmpty }
    }

    public let responses: AsyncStream<Response>
    private let received: AsyncStream<Response>.Continuation
    private let configuration: Configuration
    private let center: Center
    private let schedules = AsyncLock(keyedBy: String.self)
    private let history = Mutex<[String: History]>([:])

    public convenience init?(_ configuration: Configuration = .init(), categories: Set<UNNotificationCategory>? = nil, for bundle: Bundle = .main) {
        switch UTType.applicationBundle.preferredFilenameExtension {
        case let suffix? where bundle == .main && bundle.bundleIdentifier?.isEmpty == false && suffix == bundle.bundleURL.pathExtension:
            self.init(center: .current, configuration)
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            switch categories {
            case let categories?: center.setNotificationCategories(categories)
            case nil: break
            }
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
            let requests = wanted.reversed().uniqued(on: { $0.name }).reversed().map { entry in UNNotificationRequest(identifier: prefix + entry.name, content: entry.content, trigger: entry.trigger) }
            let allowed = requests.isEmpty ? true : try await authorized()
            try HostingError.checkCancellation()
            return try await withTaskCancellationShield { () async throws(HostingError) in
                let identifiers = Set(requests.lazy.map { $0.identifier })
                let scheduled = Set(requests.lazy.filter { $0.trigger != nil }.map { $0.identifier })
                let previous = history.withLock { $0[prefix] ?? History() }
                let delivered = await center.delivered().filter { $0.identifier.utf8.starts(with: prefix.utf8) }
                let (obsolete, retained) = delivered.partitioned { keep?($0.identifier, $0.date) ?? identifiers.contains($0.identifier) }
                let restored: Set<String> = configuration.suppressDelivered ? Set(retained.compactMap { previous.observed[$0.identifier] == $0.date ? nil : $0.identifier }) : []
                let shown = previous.displayed.union(restored)
                let submissions = (allowed ? requests : []).filter { $0.trigger != nil || !shown.contains($0.identifier) }
                var failures: [(identifier: String, error: HostingError)] = []
                await submissions.async.forEach { request in do { try await center.add(request) } catch { failures.append((request.identifier, HostingError(error))) } }
                let immediate = allowed ? identifiers.subtracting(scheduled).subtracting(failures.lazy.map { $0.identifier }) : []
                let observed = configuration.suppressDelivered ? Dictionary(delivered.lazy.map { ($0.identifier, $0.date) }, uniquingKeysWith: max) : [:]
                let next = History(displayed: immediate, observed: observed)
                history.withLock { $0[prefix] = next.isEmpty ? nil : next }
                let pending = scheduled.union(immediate.subtracting(restored))
                withdraw(await center.pending().filter { $0.utf8.starts(with: prefix.utf8) && !pending.contains($0) }, by: center.removePending)
                let replacements = immediate.subtracting(shown)
                withdraw(obsolete.compactMap { replacements.contains($0.identifier) ? nil : $0.identifier }, by: center.removeDelivered)
                try HostingError(failures.map { $0.error })?.raise()
                return allowed
            }
        }
    }

    public func removeDelivered(in scope: String, through date: Date) async throws(HostingError) {
        let prefix = Self.prefix(for: scope)
        try await schedules.withLock(for: prefix) { () async throws(HostingError) in
            await withTaskCancellationShield {
                let obsolete = await center.delivered().filter { $0.identifier.utf8.starts(with: prefix.utf8) && $0.date <= date }
                let retired = configuration.suppressDelivered ? obsolete : []
                history.withLock { histories in
                    var current = histories[prefix] ?? History()
                    current.observed.merge(retired.lazy.map { ($0.identifier, $0.date) }, uniquingKeysWith: max)
                    histories[prefix] = current.isEmpty ? nil : current
                }
                withdraw(obsolete.map(\.identifier), by: center.removeDelivered)
            }
        }
    }

    private func authorized() async throws(HostingError) -> Bool {
        switch configuration.asking {
        case let options?: try await HostingError.catching { try await center.requestAuthorization(configuration.openSettings == nil ? options : options.union(.providesAppNotificationSettings)) }
        case nil: [UNAuthorizationStatus.authorized, .provisional].contains(await center.authorizationStatus())
        }
    }

    private func withdraw(_ identifiers: [String], by remove: ([String]) -> Void) {
        switch identifiers {
        case []: ()
        default: remove(identifiers)
        }
    }

    private static func prefix(for scope: String) -> String {
        let scalars = scope.precomposedStringWithCanonicalMapping.unicodeScalars
        return String(scalars.replacing("%".unicodeScalars, with: "%25".unicodeScalars).replacing(".".unicodeScalars, with: "%2E".unicodeScalars)) + "."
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
        let information = request.content.userInfo.compactMap { key, value -> (String, String)? in (key as? String).flatMap { name in (value as? String).map { (name, $0) } } }
        responses.yield(Response(identifier: request.identifier, category: request.content.categoryIdentifier, information: Dictionary(information) { _, last in last }, action: action))
        completion()
    }
}

extension NotificationDelivery: UNUserNotificationCenterDelegate {
    public func userNotificationCenter(_: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler present: @escaping (UNNotificationPresentationOptions) -> Void) {
        present(configuration.foreground?(notification) ?? configuration.presenting)
    }

    public func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler finish: @escaping () -> Void) {
        Self.receive(response.notification.request, actionIdentifier: response.actionIdentifier, text: (response as? UNTextInputNotificationResponse)?.userText, into: received, completion: finish)
    }

    public func userNotificationCenter(_: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) { configuration.openSettings?(notification) }
}
