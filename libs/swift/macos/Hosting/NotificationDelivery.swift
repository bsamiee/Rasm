internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Privacy
internal import Synchronization
public import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

public final class NotificationDelivery: NSObject, Sendable {
    private static let scopeKey = "notification.scope"

    public struct Response: Hashable, Sendable {
        public enum Action: Hashable, Sendable {
            case opened
            case dismissed
            case chosen(String)
            case answered(String, text: String)
        }

        public let scope: String?
        public let category: String
        public let information: [String: String]
        public let action: Action
    }

    @MemberwiseInit(.public) public struct Configuration: Sendable {
        public var presenting: UNNotificationPresentationOptions = [.banner, .list, .sound]
        public var bufferingPolicy: AsyncStream<Response>.Continuation.BufferingPolicy = .unbounded
        public var openSettings: (@Sendable (UNNotification?) -> Void)? = nil
        public var foreground: (@Sendable (UNNotification) async -> UNNotificationPresentationOptions)? = nil
        public var respond: (@Sendable (Response) async -> Void)? = nil
        public var suppressDelivered = false
        public var replacesChangedContent = false
    }

    struct Notice: Equatable, Sendable {
        let identifier: String
        let scope: String?
        let date: Date

        init(_ identifier: String, scope: String?, date: Date = .distantFuture) { (self.identifier, self.scope, self.date) = (identifier, scope, date) }

        init(_ request: UNNotificationRequest, date: Date = .distantFuture) { self.init(request.identifier, scope: request.content.userInfo[scopeKey] as? String, date: date) }
    }

    struct Center: Sendable {
        static let current = Self(
            delivery: Permission.delivery, add: { try await UNUserNotificationCenter.current().add($0) },
            pending: { await UNUserNotificationCenter.current().pendingNotificationRequests().map { request in Notice(request) } },
            delivered: { await UNUserNotificationCenter.current().deliveredNotifications().map { delivered in Notice(delivered.request, date: delivered.date) } },
            removePending: { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0) },
            removeDelivered: { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0) })

        let delivery: @Sendable () async -> Permission.Delivery?
        let add: @Sendable (UNNotificationRequest) async throws(any Error) -> Void
        let pending: @Sendable () async -> [Notice]
        let delivered: @Sendable () async -> [Notice]
        let removePending: @Sendable ([String]) -> Void
        let removeDelivered: @Sendable ([String]) -> Void

        func withdraw(pending: [String] = [], delivered: [String]) {
            let removals = [(pending, removePending), (delivered, removeDelivered)]
            removals.filter { !$0.0.isEmpty }.forEach { identifiers, remove in remove(identifiers) }
        }
    }

    private struct Presentation: Equatable, Sendable {
        let title: String
        let subtitle: String
        let body: String
        let badge: Int?
        let interruption: UNNotificationInterruptionLevel

        init(_ content: UNNotificationContent) { (title, subtitle, body, badge, interruption) = (content.title, content.subtitle, content.body, content.badge?.intValue, content.interruptionLevel) }
    }

    private struct History: Sendable {
        var displayed: [String: Presentation] = [:]
        var observed: [String: Date] = [:]

        var isEmpty: Bool { displayed.isEmpty && observed.isEmpty }
    }

    public let responses: AsyncStream<Response>
    private let received: AsyncStream<Response>.Continuation
    private let configuration: Configuration
    private let center: Center
    private let schedules = AsyncLock(keyedBy: String.self)
    private let history = Mutex<[String: History]>([:])

    public convenience init?(_ configuration: Configuration = .init(), for bundle: Bundle = .main) {
        switch bundle.bundleIdentifier {
        case .some where bundle == .main && AppIdentity.isApplication:
            self.init(center: .current, configuration)
            UNUserNotificationCenter.current().delegate = self
        default: return nil
        }
    }

    public convenience init?(_ configuration: Configuration = .init(), categories: Set<UNNotificationCategory>, for bundle: Bundle = .main) {
        self.init(configuration, for: bundle)
        UNUserNotificationCenter.current().setNotificationCategories(categories)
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
        try await schedules.withLock(for: scope) { () async throws(HostingError) in
            let delivery = wanted.isEmpty ? nil : await center.delivery()
            let allowed = wanted.isEmpty || delivery?.canDeliver == true
            let requests = (allowed ? wanted : []).reversed().uniqued(on: { entry in entry.name }).reversed().compactMap { entry -> UNNotificationRequest? in
                let content = entry.content.mutableCopy() as? UNMutableNotificationContent
                content?.userInfo[Self.scopeKey] = scope
                content?.badge = delivery?.badge == .enabled ? entry.content.badge : nil
                let sound = delivery?.sound == .enabled ? entry.content.sound : nil
                let route: (UNNotificationInterruptionLevel, UNNotificationSound?) =
                    switch entry.content.interruptionLevel {
                    case .timeSensitive where delivery?.priority != .enabled: (.active, sound)
                    case .critical where delivery?.critical != .enabled: (.active, sound.map { _ in .default })
                    case .critical: (.critical, entry.content.sound)
                    case .active, .passive, .timeSensitive: (entry.content.interruptionLevel, sound)
                    @unknown default: (.active, sound)
                    }
                content?.interruptionLevel = route.0
                content?.sound = route.1
                return content.map { content in UNNotificationRequest(identifier: Self.identifier(of: entry.name, in: scope), content: content, trigger: entry.trigger) }
            }
            try HostingError.checkCancellation()
            return try await withTaskCancellationShield { () async throws(HostingError) in
                let identifiers = Set(requests.lazy.map { $0.identifier })
                let scheduled = Set(requests.lazy.filter { $0.trigger != nil }.map { $0.identifier })
                let previous = history.withLock { $0[scope] ?? History() }
                let delivered = await center.delivered().filter { notice in notice.scope == scope }
                let (obsolete, retained) = delivered.partitioned { allowed && (keep?($0.identifier, $0.date) ?? identifiers.contains($0.identifier)) }
                let restored: Set<String> = configuration.suppressDelivered ? Set(retained.compactMap { previous.observed[$0.identifier] == $0.date ? nil : $0.identifier }) : []
                let unchanged = requests.compactMap { request -> String? in
                    previous.displayed[request.identifier].flatMap { displayed in !configuration.replacesChangedContent || displayed == Presentation(request.content) ? request.identifier : nil }
                }
                let shown = Set(unchanged).union(restored)
                let submissions = requests.filter { $0.trigger != nil || !shown.contains($0.identifier) }
                var failures: [(identifier: String, error: HostingError)] = []
                await submissions.async.forEach { request in do { try await center.add(request) } catch { failures.append((request.identifier, HostingError(error))) } }
                let accepted = identifiers.subtracting(failures.lazy.map { $0.identifier })
                let immediate = accepted.subtracting(scheduled)
                let observed = configuration.suppressDelivered ? Dictionary(delivered.lazy.map { ($0.identifier, $0.date) }, uniquingKeysWith: max) : [:]
                let displayed = Dictionary(uniqueKeysWithValues: requests.filter { immediate.contains($0.identifier) }.map { ($0.identifier, Presentation($0.content)) })
                let next = History(displayed: displayed, observed: observed)
                history.withLock { $0[scope] = next.isEmpty ? nil : next }
                let pending = accepted.subtracting(restored.subtracting(scheduled))
                let replacements = immediate.subtracting(shown)
                center.withdraw(
                    pending: await center.pending().compactMap { notice in notice.scope == scope && !pending.contains(notice.identifier) ? notice.identifier : nil },
                    delivered: obsolete.compactMap { replacements.contains($0.identifier) ? nil : $0.identifier })
                try HostingError(failures.map { $0.error })?.raise()
                return allowed
            }
        }
    }

    public func removeDelivered(in scope: String, through date: Date) async throws(HostingError) {
        try await schedules.withLock(for: scope) { () async throws(HostingError) in
            await withTaskCancellationShield {
                let obsolete = await center.delivered().filter { notice in notice.scope == scope && notice.date <= date }
                let retired = configuration.suppressDelivered ? obsolete : []
                history.withLock { histories in
                    var current = histories[scope] ?? History()
                    current.observed.merge(retired.lazy.map { ($0.identifier, $0.date) }, uniquingKeysWith: max)
                    histories[scope] = current.isEmpty ? nil : current
                }
                center.withdraw(delivered: obsolete.map(\.identifier))
            }
        }
    }

    static func identifier(of name: String, in scope: String) -> String {
        var fields = URLComponents()
        fields.queryItems = [URLQueryItem(name: scope, value: name)]
        return fields.percentEncodedQuery ?? fields.description
    }

    // --- [RESPONSES]

    static func response(to request: UNNotificationRequest, actionIdentifier: String, text: String?) -> Response {
        let action: Response.Action =
            switch (actionIdentifier, text) {
            case (UNNotificationDefaultActionIdentifier, _): .opened
            case (UNNotificationDismissActionIdentifier, _): .dismissed
            case (let identifier, let answer?): .answered(identifier, text: answer)
            case (let identifier, nil): .chosen(identifier)
            }
        let fields = request.content.userInfo.compactMap { key, value -> (String, String)? in (key as? String).flatMap { name in (value as? String).map { text in (name, text) } } }
        let information = Dictionary(fields) { _, last in last }
        return Response(scope: information[scopeKey], category: request.content.categoryIdentifier, information: information.filter { field in field.key != scopeKey }, action: action)
    }
}

extension NotificationDelivery: UNUserNotificationCenterDelegate {
    public func userNotificationCenter(_: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await configuration.foreground?(notification) ?? configuration.presenting
    }

    public func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let answer = Self.response(to: response.notification.request, actionIdentifier: response.actionIdentifier, text: (response as? UNTextInputNotificationResponse)?.userText)
        switch configuration.respond {
        case let respond?: await respond(answer)
        case nil: received.yield(answer)
        }
    }

    public func userNotificationCenter(_: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) { configuration.openSettings?(notification) }
}
