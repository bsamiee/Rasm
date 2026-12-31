public import CasePaths
public import Encoding
internal import Foundation
public import Host

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum PrivacyError: Equatable {
    case denied(Permission, to: String?)
    case notDetermined(Permission, to: String?)
    case restricted(Permission)
    case unavailable(Permission)
    case notificationUnavailable(Permission)
    case host(HostError)

    public var recoverySuggestion: String? {
        switch self {
        case .denied(let permission, let name?), .notDetermined(let permission, let name?):
            String(localized: "Turn on \(String(localized: permission.title)) for \(name) in System Settings, under Privacy & Security.", bundle: .module)
        case .denied(let permission, nil), .notDetermined(let permission, nil):
            String(localized: "Turn on \(String(localized: permission.title)) for this app in System Settings, under Privacy & Security.", bundle: .module)
        case .restricted(let permission): String(localized: "Access to \(String(localized: permission.title)) is restricted on this Mac.", bundle: .module)
        case .unavailable, .notificationUnavailable, .host: nil
        }
    }
}
