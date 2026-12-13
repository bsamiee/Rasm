public import CasePaths
public import Encoding
internal import Foundation
public import Host
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct PrivacyError: DomainError, Equatable {
    @CasePathable @ErrorReason public enum Reason: Equatable {
        case denied(Permission.Denial)
        case notificationUnavailable(Permission)
        case host(HostError)
        case system(Errno)

        public var recoverySuggestion: String? {
            switch self {
            case .denied(let denial): denial.recoverySuggestion
            case .notificationUnavailable, .host, .system: nil
            }
        }
    }
}
