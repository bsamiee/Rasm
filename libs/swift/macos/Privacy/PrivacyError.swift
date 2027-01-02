public import CasePaths
public import Concurrency
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum PrivacyError: CancellableError, Equatable {
    case denied(Permission, to: String?)
    case notDetermined(Permission, to: String?)
    case restricted(Permission)
    case unavailable(Permission)
    case registration(LocalizedStringResource, recovery: LocalizedStringResource?)
    case request(NSError)
    case cancelled

    public var message: LocalizedStringResource? {
        switch self {
        case .denied(let permission, let name?), .notDetermined(let permission, let name?): .init("\(name) needs \(permission.title, format: .localized).", bundle: .module)
        case .denied(let permission, nil), .notDetermined(let permission, nil): .init("This app needs \(permission.title, format: .localized).", bundle: .module)
        case .restricted(let permission): .init("A restriction on this Mac blocks \(permission.title, format: .localized).", bundle: .module)
        case .unavailable(let permission): .init("\(permission.title, format: .localized) has no state to read right now.", bundle: .module)
        case .registration(let message, _): message
        case .request: .init("macOS could not complete the request.", bundle: .module)
        case .cancelled: .init("The request was cancelled.", bundle: .module)
        }
    }

    public var recovery: LocalizedStringResource? {
        switch self {
        case .denied(let permission, _), .notDetermined(let permission, _): .init("Turn it on in \(permission.settings.path, format: .localized).", bundle: .module)
        case .registration(_, let recovery): recovery
        case .request: .init("Try again or review access in System Settings.", bundle: .module)
        case .restricted, .unavailable, .cancelled: nil
        }
    }

    public var errorDescription: String? { message.map { message in String(localized: message) } ?? underlyingErrors.first?.localizedDescription }
    public var recoverySuggestion: String? { recovery.map { recovery in String(localized: recovery) } ?? underlyingRecoverySuggestion }
}
