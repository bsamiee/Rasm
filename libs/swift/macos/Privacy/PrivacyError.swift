public import CasePaths
public import Encoding
internal import Foundation
public import Host

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum PrivacyError: Equatable {
    case denied(Permission, to: String?)
    case notDetermined(Permission, to: String?)
    case restricted(Permission)
    case notificationUnavailable(Permission)
    case host(HostError)

    public var recoverySuggestion: String? {
        switch self {
        case .denied(let permission, let name?), .notDetermined(let permission, let name?):
            String(localized: "Turn on \(String(localized: permission.title)) for \(name) in System Settings, under Privacy & Security.", bundle: .module)
        case .denied(let permission, nil), .notDetermined(let permission, nil):
            String(localized: "Turn on \(String(localized: permission.title)) for this app in System Settings, under Privacy & Security.", bundle: .module)
        case .restricted(let permission): String(localized: "A profile manages \(String(localized: permission.title)) on this Mac. Ask whoever manages the Mac to allow it.", bundle: .module)
        case .notificationUnavailable, .host: nil
        }
    }
}
