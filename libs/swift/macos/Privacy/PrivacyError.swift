public import CasePaths
public import Concurrency
public import Encoding
public import Foundation
public import Host

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum PrivacyError: CancellableError, Equatable {
    case denied(Permission, to: String?)
    case notDetermined(Permission, to: String?)
    case restricted(Permission)
    case unavailable(Permission)
    case notificationUnavailable(Permission)
    case host(HostError)
    case notifications(NSError)
    case cancelled

    public var recoverySuggestion: String? { recoverySuggestion(in: .current) }

    public func recoverySuggestion(in locale: Locale) -> String? {
        func title(of permission: Permission) -> String {
            var resource = permission.title
            resource.locale = locale
            return String(localized: resource)
        }
        return switch self {
        case .denied(let permission, let name?), .notDetermined(let permission, let name?):
            String(localized: .init("Turn on \(title(of: permission)) for \(name) in System Settings, under Privacy & Security.", locale: locale, bundle: .module))
        case .denied(let permission, nil), .notDetermined(let permission, nil):
            String(localized: .init("Turn on \(title(of: permission)) for this app in System Settings, under Privacy & Security.", locale: locale, bundle: .module))
        case .restricted(let permission): String(localized: .init("Access to \(title(of: permission)) is restricted on this Mac.", locale: locale, bundle: .module))
        case .host, .notifications: underlyingRecoverySuggestion
        case .unavailable, .notificationUnavailable, .cancelled: nil
        }
    }
}
