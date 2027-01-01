internal import Concurrency
public import Foundation
internal import UniformTypeIdentifiers
public import UserNotifications

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Permission.Status {
    public init(_ authorization: UNAuthorizationStatus, options: UNAuthorizationOptions = []) {
        self =
            switch authorization {
            case .authorized: .granted
            case .provisional: options.contains(.provisional) ? .granted : .notDetermined
            case .notDetermined: .notDetermined
            case .denied: .denied
            @unknown default: .unavailable
            }
    }
}

extension Permission {
    private static let isNotificationHost = {
        let bundle = Bundle.main
        let type = try? bundle.bundleURL.resourceValues(forKeys: [.contentTypeKey]).contentType
        return bundle.bundleIdentifier?.isEmpty == false && (type == .applicationBundle || type == .applicationExtension)
    }()

    @concurrent public static func notificationSettings<Value: Sendable>(_ read: @Sendable (UNNotificationSettings) -> Value) async -> Value? {
        let settings = !Task.isCancelled && isNotificationHost ? await UNUserNotificationCenter.current().notificationSettings() : nil
        return Task.isCancelled ? nil : settings.map(read)
    }

    public static func notificationStatus(options: UNAuthorizationOptions = []) async -> Status { await notificationSettings { Status($0.authorizationStatus, options: options) } ?? .unavailable }

    @concurrent @discardableResult public static func requestNotifications(options: UNAuthorizationOptions) async throws(PrivacyError) -> Status {
        try PrivacyError.checkCancellation()
        let turn = isNotificationHost ? prompting : nil
        return try await turn?.withLock { () async throws(PrivacyError) -> Status in
            let reply = Deferred<Status, PrivacyError>()
            let request = Task.immediate {
                do {
                    _ = try await UNUserNotificationCenter.current().requestAuthorization(options: options)
                    try Task.checkCancellation()
                    reply.resolve(await notificationStatus(options: options))
                } catch { reply.resolve(with: .failure(error is CancellationError ? .cancelled : .notifications(error as NSError))) }
            }
            defer { request.cancel() }
            return try await reply.value()
        } ?? .unavailable
    }

    public static func notificationSettingsURL(for bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> URL? {
        let pane = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        return switch bundleIdentifier {
        case let id? where !id.isEmpty: pane?.appending(queryItems: [URLQueryItem(name: "id", value: id)])
        default: pane
        }
    }
}
